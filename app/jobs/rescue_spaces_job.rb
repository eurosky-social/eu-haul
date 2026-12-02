# RescueSpacesJob - a spaces-only pass for a migration that already completed
#
# Accounts that moved after spaces went live (1 December 2026) but before
# eu-haul moved spaces, or that got a space after their spaces stage ran,
# left those spaces on the old PDS. While the old account still exists the
# user can sign in to both accounts once from the status page
# (MigrationsController#rescue_spaces) and this job copies them over. No PLC
# step: the DID already points to the new PDS.
#
# What This Job Does:
#   1. Lists the account's spaces on the old PDS and on the new one
#   2. Moves the spaces the new PDS doesn't list, and the ones it lists with
#      other data than the old PDS but still the data eu-haul left there
#      (progress_data['spaces_synced_data']): a failed re-sync before
#      activation leaves those stale (INF-141). A space written to on the
#      new PDS since the move is left alone: importing the old copy would
#      replace those records.
#   3. Records the outcome in progress_data['spaces_rescue_*']; space files
#      that keep failing join progress_data['failed_space_blobs'] and the
#      usual file retries
#   4. Clears the sessions, keeping the new-PDS one while files are missing
#
# Never changes the migration's status. Errors are recorded for the status
# page, not raised, except rate limits (retried).
#
# Queue: :migrations

class RescueSpacesJob < ApplicationJob
  queue_as :migrations
  retry_on GoatService::RateLimitError, wait: :polynomially_longer, attempts: 5

  def perform(migration_id)
    migration = Migration.find(migration_id)
    unless migration.completed?
      Rails.logger.info("[RescueSpacesJob] #{migration.token} is #{migration.status}, not completed; skipping")
      return
    end

    Rails.logger.info("[RescueSpacesJob] Spaces-only pass for #{migration.token} (#{migration.did})")
    goat = GoatService.new(migration)

    old_spaces = begin
      goat.list_spaces(:old)
    rescue GoatService::SpacesUnsupportedError
      [] # an old PDS without spaces left none behind
    end
    on_new = SpaceTransferService.commit_data(old_spaces.any? ? goat.list_spaces(:new) : [])
    missing = old_spaces.reject { |entry| on_new.key?(entry['space']) }
    stale = stale_spaces(migration, old_spaces, on_new)
    moving = missing + stale

    result = SpaceTransferService.new(migration, goat: goat).transfer(moving)
    record_synced_data(migration, goat, moving)

    migration.merge_progress!(
      'spaces_rescue_total' => old_spaces.length,
      'spaces_rescue_skipped' => old_spaces.length - moving.length,
      'spaces_rescue_updated' => stale.length,
      'spaces_rescue_moved' => result.spaces,
      'space_blobs_rescued' => result.blobs,
      'failed_space_blobs' => (migration.missing_space_blobs + result.failed_blobs).uniq,
      'spaces_rescue_completed_at' => Time.current.iso8601
    )
    resolve_resync_error(migration)
    RetryFailedBlobsJob.schedule_for_space_files(migration, result.quota_error) if result.quota_error
    Rails.logger.info("[RescueSpacesJob] #{migration.token}: moved #{result.spaces} of #{old_spaces.length} spaces " \
                      "(#{stale.length} of them stale, #{old_spaces.length - moving.length} left as they are), " \
                      "#{result.blobs} files")
    release_sessions(migration)
  rescue GoatService::RateLimitError
    raise # retried; the sessions stay until then
  rescue GoatService::SpacesUnsupportedError => e
    record_failure(migration, "#{migration.new_pds_host} has no spaces support (#{e.message})")
  rescue ActiveRecord::RecordNotFound
    Rails.logger.error("[RescueSpacesJob] Migration not found: #{migration_id}")
  rescue StandardError => e
    record_failure(migration, e.message)
  end

  private

  # Listed on both, with other data on the new PDS than on the old one, but
  # still the data eu-haul left there: nobody wrote to it on the new PDS
  def stale_spaces(migration, old_spaces, on_new)
    synced = migration.progress_data['spaces_synced_data'] || {}
    old_spaces.select do |entry|
      ref = entry['space']
      on_new.key?(ref) && on_new[ref] != entry['data'] && synced.key?(ref) && on_new[ref] == synced[ref]
    end
  end

  # What the new PDS holds now for the spaces just moved, so a later pass
  # can tell them apart from spaces written to since
  def record_synced_data(migration, goat, moved)
    return if moved.empty?

    refs = moved.map { |entry| entry['space'] }
    now = SpaceTransferService.commit_data(goat.list_spaces(:new)).slice(*refs)
    migration.merge_progress!('spaces_synced_data' => (migration.progress_data['spaces_synced_data'] || {}).merge(now))
  rescue StandardError => e
    Rails.logger.warn("[RescueSpacesJob] #{migration.token}: could not read the spaces on the new PDS: #{e.message}")
  end

  # A pass that went through updated what the failed re-sync left stale
  def resolve_resync_error(migration)
    return if migration.progress_data['spaces_resync_error'].blank?

    migration.merge_progress!('spaces_resync_error' => nil, 'spaces_resync_recovered_at' => Time.current.iso8601)
  end

  def record_failure(migration, message)
    Rails.logger.error("[RescueSpacesJob] #{migration.token}: #{message}")
    migration.merge_progress!('spaces_rescue_error' => message.to_s.truncate(500),
                              'spaces_rescue_completed_at' => Time.current.iso8601)
    release_sessions(migration)
  end

  # The old session is only needed here. The new one stays for the file
  # retries while files are missing, as after a migration.
  def release_sessions(migration)
    migration.reload.clear_credentials!(keep_new_pds_session: migration.files_missing?)
  rescue StandardError => e
    Rails.logger.error("[RescueSpacesJob] Could not clear the sessions of #{migration.token}: #{e.message}")
  end
end
