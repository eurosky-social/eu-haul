# frozen_string_literal: true

require 'rails_helper'

RSpec.describe RescueSpacesJob, type: :job do
  let(:did) { "did:plc:rescue#{SecureRandom.hex(4)}" }
  let(:left_behind) { "at:space/#{did}/com.example.forum/general" }
  let(:already_moved) { "at:space/did:plc:someoneelse/com.example.forum/main" }
  let(:migration) do
    Migration.create!(
      email: 'test@example.com',
      did: did,
      old_handle: 'test.old.example',
      old_pds_host: 'https://old.pds.example',
      new_handle: 'test.new.example',
      new_pds_host: 'https://new.pds.example',
      status: :completed
    )
  end
  let(:goat) { instance_double(GoatService) }
  let(:transfer) { instance_double(SpaceTransferService) }

  before do
    migration.set_old_pds_tokens!(access_token: 'oa', refresh_token: 'or')
    migration.set_new_pds_tokens!(access_token: 'na', refresh_token: 'nr')
    allow(GoatService).to receive(:new).with(migration).and_return(goat)
    allow(SpaceTransferService).to receive(:new).with(migration, goat: goat).and_return(transfer)
    allow(goat).to receive(:list_spaces).with(:old).and_return([{ 'space' => left_behind }, { 'space' => already_moved }])
    allow(goat).to receive(:list_spaces).with(:new).and_return([{ 'space' => already_moved }])
  end

  it 'moves only the spaces the new PDS does not list, and clears the sessions' do
    expect(transfer).to receive(:transfer).with([{ 'space' => left_behind }])
      .and_return(SpaceTransferService::Result.new(spaces: 1, repos: 1, blobs: 2, failed_blobs: []))

    described_class.perform_now(migration.id)

    migration.reload
    expect(migration).to be_completed
    expect(migration.progress_data).to include('spaces_rescue_total' => 2, 'spaces_rescue_skipped' => 1,
                                               'spaces_rescue_moved' => 1, 'space_blobs_rescued' => 2)
    expect(migration.progress_data['spaces_rescue_completed_at']).to be_present
    expect(migration.has_old_pds_tokens?).to be(false)
    expect(migration.has_new_pds_tokens?).to be(false)
  end

  it 'keeps the new-PDS session while space files are missing' do
    allow(transfer).to receive(:transfer).and_return(
      SpaceTransferService::Result.new(spaces: 1, repos: 1, blobs: 0, failed_blobs: [{ 'space' => left_behind, 'cid' => 'bafy' }])
    )

    described_class.perform_now(migration.id)

    migration.reload
    expect(migration.missing_space_blobs).to eq([{ 'space' => left_behind, 'cid' => 'bafy' }])
    expect(migration.has_old_pds_tokens?).to be(false)
    expect(migration.has_new_pds_tokens?).to be(true)
  end

  it 'records a refusal for the status page without changing the status' do
    allow(transfer).to receive(:transfer).and_raise(GoatService::SpaceImportRejectedError, 'UnsupportedPolicy')

    described_class.perform_now(migration.id)

    migration.reload
    expect(migration).to be_completed
    expect(migration.progress_data['spaces_rescue_error']).to include('UnsupportedPolicy')
  end

  # After a failed re-sync before activation, spaces the new PDS lists can
  # hold the state of the spaces stage. The pass updates them, unless they
  # were written to on the new PDS since (INF-141).
  context 'after a failed re-sync before activation' do
    let(:untouched) { "at:space/#{did}/com.example.forum/untouched" }
    let(:written) { "at:space/#{did}/com.example.forum/written" }
    let(:moved_entries) { [] }

    before do
      migration.merge_progress!('spaces_resync_error' => 'com.atproto.space.getRepo: 502',
                                'spaces_synced_data' => { untouched => 'v1', written => 'v1', already_moved => 'v1' })
      allow(goat).to receive(:list_spaces).with(:old).and_return([
        { 'space' => untouched, 'data' => 'v2' },   # changed on the old PDS after the sync
        { 'space' => written, 'data' => 'v2' },     # ... and on the new PDS too
        { 'space' => already_moved, 'data' => 'v1' } # in sync
      ])
      new_spaces = [{ 'space' => untouched, 'data' => 'v1' }, { 'space' => written, 'data' => 'v3' },
                    { 'space' => already_moved, 'data' => 'v1' }]
      allow(goat).to receive(:list_spaces).with(:new).and_return(new_spaces, new_spaces.map do |entry|
        entry['space'] == untouched ? entry.merge('data' => 'v2') : entry
      end)
      allow(transfer).to receive(:transfer) do |entries|
        moved_entries.concat(entries)
        SpaceTransferService::Result.new(spaces: entries.length, repos: entries.length, blobs: 0, failed_blobs: [])
      end
    end

    it 'updates the stale spaces nobody wrote to on the new PDS, and only those' do
      described_class.perform_now(migration.id)

      expect(moved_entries.map { |entry| entry['space'] }).to eq([untouched])
      expect(migration.reload.progress_data).to include('spaces_rescue_updated' => 1, 'spaces_rescue_skipped' => 2)
    end

    it 'clears the re-sync error and records what the new PDS holds now' do
      described_class.perform_now(migration.id)

      progress = migration.reload.progress_data
      expect(progress['spaces_resync_error']).to be_nil
      expect(progress['spaces_resync_recovered_at']).to be_present
      expect(progress['spaces_synced_data']).to include(untouched => 'v2', written => 'v1')
    end

    it 'keeps the re-sync error when the pass fails' do
      allow(transfer).to receive(:transfer).and_raise(GoatService::SpaceRequestError, '500')

      described_class.perform_now(migration.id)

      expect(migration.reload.progress_data['spaces_resync_error']).to be_present
    end
  end

  it 'leaves a listed space alone without the data of the last sync (migrations before INF-141)' do
    allow(goat).to receive(:list_spaces).with(:old).and_return([{ 'space' => already_moved, 'data' => 'v2' }])
    allow(goat).to receive(:list_spaces).with(:new).and_return([{ 'space' => already_moved, 'data' => 'v1' }])
    expect(transfer).to receive(:transfer).with([])
      .and_return(SpaceTransferService::Result.new(spaces: 0, repos: 0, blobs: 0, failed_blobs: []))

    described_class.perform_now(migration.id)
  end

  it 'has nothing to do when the old PDS has no spaces support' do
    allow(goat).to receive(:list_spaces).with(:old).and_raise(GoatService::SpacesUnsupportedError, 'no')
    allow(transfer).to receive(:transfer).and_return(SpaceTransferService::Result.new(spaces: 0, repos: 0, blobs: 0, failed_blobs: []))

    described_class.perform_now(migration.id)

    expect(goat).not_to have_received(:list_spaces).with(:new)
    expect(migration.reload.progress_data['spaces_rescue_total']).to eq(0)
  end

  it 'leaves a migration that is not completed alone' do
    migration.update_columns(status: 'pending_activation')
    expect(goat).not_to receive(:list_spaces)

    described_class.perform_now(migration.id)
  end
end
