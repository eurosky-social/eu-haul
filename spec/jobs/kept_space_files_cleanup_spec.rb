# frozen_string_literal: true

require 'rails_helper'

# Space files kept until they reach the new PDS are private content. The
# privacy policy says they go with the migration record (INF-144).
RSpec.describe 'Kept space files' do
  let(:did) { "did:plc:kept#{SecureRandom.hex(4)}" }

  def migration_with_kept_file(status:)
    Migration.create!(email: 'test@example.com', did: did, old_handle: 'test.old.example',
                      old_pds_host: 'https://old.pds.example', new_handle: 'test.new.example',
                      new_pds_host: 'https://new.pds.example', status: status).tap do |migration|
      FileUtils.mkdir_p(SpaceTransferService.files_dir(migration))
      File.write(SpaceTransferService.files_dir(migration).join('bafykept'), 'PRIVATE')
    end
  end

  after { FileUtils.rm_rf(Rails.root.join('tmp', 'goat', did)) }

  it 'are deleted with a failed migration after its retention' do
    migration = migration_with_kept_file(status: :failed)
    migration.update_columns(updated_at: (CleanupOldMigrationsJob::FAILED_RETENTION + 1.hour).ago)

    CleanupOldMigrationsJob.perform_now

    expect(Migration.exists?(migration.id)).to be(false)
    expect(Dir.exist?(SpaceTransferService.files_dir(migration))).to be(false)
  end

  it 'are deleted with a completed migration' do
    migration = migration_with_kept_file(status: :completed)

    DeleteMigrationJob.perform_now(migration.id)

    expect(Dir.exist?(SpaceTransferService.files_dir(migration))).to be(false)
  end

  it 'stay while another migration of the same account may need them' do
    old = migration_with_kept_file(status: :failed)
    old.update_columns(updated_at: (CleanupOldMigrationsJob::FAILED_RETENTION + 1.hour).ago)
    Migration.create!(email: 'test@example.com', did: did, old_handle: 'test.old.example',
                      old_pds_host: 'https://old.pds.example', new_handle: 'test.new.example',
                      new_pds_host: 'https://new.pds.example', status: :pending_spaces)

    CleanupOldMigrationsJob.perform_now

    expect(File.file?(SpaceTransferService.files_dir(old).join('bafykept'))).to be(true)
  end

  describe 'in the privacy policy', type: :request do
    it 'are described while the spaces move is on' do
      allow(EuroskyConfig).to receive(:move_spaces?).and_return(true)

      get EuroskyConfig::PRIVACY_POLICY_URL

      expect(response.body).to include('is kept on our server until it is sent')
    end

    it 'are not mentioned while it is off' do
      get EuroskyConfig::PRIVACY_POLICY_URL

      expect(response.body).not_to include('Your atproto spaces')
    end
  end
end
