# SpacesPlcGate - no PLC operation until the account's spaces are on the new PDS
#
# The PLC operation is the point of no return: from then on apps read the
# account's spaces from the new PDS. UpdatePlcJob runs this right before it
# signs (before the email code is used up), whatever path led there - the
# spaces stage, a retry, a re-authentication of a failed migration. It does
# not trust an earlier stage's result: spaces can be created or written to
# while the migration waits for the code.
#
#   1. Lists the account's spaces on the old PDS. None (or no spaces
#      support there): nothing to check.
#   2. With the spaces move off: stops (SpacesNotMovedError).
#   3. Lists them on the new PDS and moves again every space whose repo
#      there differs or is missing, and the settings of every space the
#      account runs. Repos are compared by their commit data (a hash over
#      the repo's records), not repoRev: an import writes a new revision,
#      so the revisions never match (seen in the EUR-696 rehearsal).
#   4. Lists again and stops (SpacesOutOfSyncError) unless every space of
#      the old PDS is on the new one with the same repo state.
#
# Space files that fail or wait for the upload quota don't stop it; they
# are tracked in progress_data['failed_space_blobs'] like the public ones.
# Errors from the spaces calls (SpacesCheckFailedError,
# SpacesUnsupportedError, SpaceImportRejectedError, network) propagate: the
# caller stops before signing.
#
# Usage:
#   SpacesPlcGate.new(migration, goat: goat).check!
class SpacesPlcGate
  class SpacesNotMovedError < GoatService::GoatError; end
  class SpacesOutOfSyncError < GoatService::GoatError; end

  attr_reader :migration, :goat, :logger

  def initialize(migration, goat:, logger: Rails.logger)
    @migration = migration
    @goat = goat
    @logger = logger
  end

  def check!
    old_spaces = begin
      goat.list_spaces(:old)
    rescue GoatService::SpacesUnsupportedError
      [] # a PDS without spaces holds none
    end
    if old_spaces.empty?
      record(spaces: 0, resynced: 0)
      return
    end

    migration.merge_progress!('spaces_total' => old_spaces.length)
    unless EuroskyConfig.move_spaces?
      raise SpacesNotMovedError,
            "Spaces not moved yet: the account has #{old_spaces.length} spaces, and this eu-haul does not move spaces yet"
    end

    stale = out_of_sync(old_spaces, goat.list_spaces(:new))
    own = old_spaces.map { |entry| entry['space'] }.select { |ref| GoatService.space_authority(ref) == migration.did }
    transfer = SpaceTransferService.new(migration, goat: goat, logger: logger)
    if stale.any?
      logger.info("[SpacesPlcGate] #{migration.token}: #{stale.length} of #{old_spaces.length} spaces " \
                  "changed or missing on #{migration.new_pds_host}; moving them again before the PLC step")
      result = transfer.transfer(stale)
      note_files(result)
    end
    transfer.refresh_settings(own - stale.map { |entry| entry['space'] })

    still = out_of_sync(old_spaces, goat.list_spaces(:new))
    if still.any?
      refs = still.map { |entry| entry['space'] }
      raise SpacesOutOfSyncError,
            "Spaces not in sync: #{refs.length} spaces differ on #{migration.new_pds_host} after moving them again " \
            "(#{refs.first(3).join(', ')}#{refs.length > 3 ? ', ...' : ''})"
    end

    record(spaces: old_spaces.length, resynced: stale.length)
    # In sync: the new PDS holds the old one's data
    migration.merge_progress!('spaces_synced_data' => SpaceTransferService.commit_data(old_spaces))
  end

  private

  # The old PDS's entries whose records the new PDS doesn't hold: missing
  # there, or with other commit data
  def out_of_sync(old_spaces, new_spaces)
    on_new = new_spaces.to_h { |entry| [entry['space'], entry] }
    old_spaces.reject do |entry|
      there = on_new[entry['space']]
      there && there['data'] == entry['data']
    end
  end

  def note_files(result)
    if result.failed_blobs.any?
      migration.merge_progress!('failed_space_blobs' => (migration.missing_space_blobs + result.failed_blobs).uniq)
    end
    RetryFailedBlobsJob.schedule_for_space_files(migration, result.quota_error) if result.quota_error
  end

  def record(spaces:, resynced:)
    migration.merge_progress!('spaces_plc_checked_at' => Time.current.iso8601,
                              'spaces_plc_checked' => spaces, 'spaces_plc_resynced' => resynced)
  end
end
