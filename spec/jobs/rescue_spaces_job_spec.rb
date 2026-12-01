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
