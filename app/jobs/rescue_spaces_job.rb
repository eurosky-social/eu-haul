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
#   2. Moves only the spaces the new PDS doesn't list. One it lists may hold
#      records written there since the move; importing the old copy would
#      replace them.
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
    on_new = old_spaces.any? ? goat.list_spaces(:new).map { |entry| entry['space'] }.compact : []
    missing = old_spaces.reject { |entry| on_new.include?(entry['space']) }

    result = SpaceTransferService.new(migration, goat: goat).transfer(missing)

    migration.merge_progress!(
      'spaces_rescue_total' => old_spaces.length,
      'spaces_rescue_skipped' => old_spaces.length - missing.length,
      'spaces_rescue_moved' => result.spaces,
      'space_blobs_rescued' => result.blobs,
      'failed_space_blobs' => (migration.missing_space_blobs + result.failed_blobs).uniq,
      'spaces_rescue_completed_at' => Time.current.iso8601
    )
    RetryFailedBlobsJob.schedule_for_space_files(migration, result.quota_error) if result.quota_error
    Rails.logger.info("[RescueSpacesJob] #{migration.token}: moved #{result.spaces} of #{old_spaces.length} spaces " \
                      "(#{old_spaces.length - missing.length} already there), #{result.blobs} files")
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
