# frozen_string_literal: true

require 'rails_helper'

# No PLC operation unless the account's spaces are on the new PDS.
RSpec.describe SpacesPlcGate do
  let(:did) { "did:plc:gate#{SecureRandom.hex(4)}" }
  let(:own) { "at:space/#{did}/com.example.forum/general" }
  let(:other) { 'at:space/did:plc:someoneelse/com.example.forum/main' }
  let(:migration) do
    Migration.create!(
      email: 'test@example.com',
      did: did,
      old_handle: 'test.old.example',
      old_pds_host: 'https://old.pds.example',
      new_handle: 'test.new.example',
      new_pds_host: 'https://new.pds.example',
      status: :pending_plc
    )
  end
  let(:goat) { instance_double(GoatService) }
  let(:transfer) { instance_double(SpaceTransferService, refresh_settings: nil) }
  let(:gate) { described_class.new(migration, goat: goat) }
  let(:no_files) { SpaceTransferService::Result.new(spaces: 1, repos: 1, blobs: 0, failed_blobs: []) }

  def entry(ref, rev, data = { '$bytes' => rev })
    { 'space' => ref, 'repoRev' => rev, 'data' => data }
  end

  before do
    allow(EuroskyConfig).to receive(:move_spaces?).and_return(true)
    allow(SpaceTransferService).to receive(:new).and_return(transfer)
  end

  it 'lets an account without spaces through without asking the new PDS' do
    allow(goat).to receive(:list_spaces).with(:old).and_return([])

    expect { gate.check! }.not_to raise_error
    expect(goat).not_to have_received(:list_spaces).with(:new)
    expect(migration.reload.progress_data['spaces_plc_checked']).to eq(0)
  end

  it 'lets an account through when the old PDS has no spaces support' do
    allow(goat).to receive(:list_spaces).with(:old).and_raise(GoatService::SpacesUnsupportedError, 'no')

    expect { gate.check! }.not_to raise_error
  end

  it 'stops an account with spaces while the spaces move is off' do
    allow(EuroskyConfig).to receive(:move_spaces?).and_return(false)
    allow(goat).to receive(:list_spaces).with(:old).and_return([entry(own, '3a')])

    expect { gate.check! }.to raise_error(SpacesPlcGate::SpacesNotMovedError, /Spaces not moved yet/)
    expect(migration.reload.progress_data['spaces_total']).to eq(1)
  end

  it 'moves nothing again when every repo matches, but refreshes the settings of its own spaces' do
    spaces = [entry(own, '3a'), entry(other, '3b')]
    allow(goat).to receive(:list_spaces).and_return(spaces)
    expect(transfer).not_to receive(:transfer)

    gate.check!

    expect(transfer).to have_received(:refresh_settings).with([own])
    expect(migration.reload.progress_data).to include('spaces_plc_checked' => 2, 'spaces_plc_resynced' => 0)
  end

  # What a later spaces-only pass compares against (INF-141)
  it 'records the commit data the spaces are in sync at' do
    allow(goat).to receive(:list_spaces).and_return([entry(own, '3a'), entry(other, '3b')])

    gate.check!

    expect(migration.reload.progress_data['spaces_synced_data'])
      .to eq(own => { '$bytes' => '3a' }, other => { '$bytes' => '3b' })
  end

  it 'moves again the spaces written to or created since the spaces stage' do
    old_side = [entry(own, '3c'), entry(other, '3b'), entry("at:space/#{did}/com.example.forum/new", '3d')]
    allow(goat).to receive(:list_spaces).with(:old).and_return(old_side)
    allow(goat).to receive(:list_spaces).with(:new).and_return([entry(own, '3a'), entry(other, '3b')], old_side)
    expect(transfer).to receive(:transfer).with([old_side[0], old_side[2]]).and_return(no_files)

    gate.check!

    expect(transfer).to have_received(:refresh_settings).with([])
    expect(migration.reload.progress_data['spaces_plc_resynced']).to eq(2)
  end

  it 'stops when a space still differs after moving it again' do
    allow(goat).to receive(:list_spaces).with(:old).and_return([entry(other, '3c')])
    allow(goat).to receive(:list_spaces).with(:new).and_return([entry(other, '3a')])
    allow(transfer).to receive(:transfer).and_return(no_files)

    expect { gate.check! }.to raise_error(SpacesPlcGate::SpacesOutOfSyncError, /1 spaces differ/)
  end

  it 'counts a repo with the same commit data as moved, whatever its revision (an import writes a new one)' do
    allow(goat).to receive(:list_spaces).with(:old).and_return([entry(other, '3a', { '$bytes' => 'x' })])
    allow(goat).to receive(:list_spaces).with(:new).and_return([entry(other, '3z', { '$bytes' => 'x' })])
    expect(transfer).not_to receive(:transfer)

    expect { gate.check! }.not_to raise_error
  end

  it 'compares the commit data, not only the revision' do
    allow(goat).to receive(:list_spaces).with(:old).and_return([entry(other, '3a', { '$bytes' => 'x' })])
    allow(goat).to receive(:list_spaces).with(:new).and_return([entry(other, '3a', { '$bytes' => 'y' })])
    allow(transfer).to receive(:transfer).and_return(no_files)

    expect { gate.check! }.to raise_error(SpacesPlcGate::SpacesOutOfSyncError)
  end

  it 'records space files that failed, without stopping' do
    allow(goat).to receive(:list_spaces).with(:old).and_return([entry(other, '3c')])
    allow(goat).to receive(:list_spaces).with(:new).and_return([], [entry(other, '3c')])
    allow(transfer).to receive(:transfer).and_return(
      SpaceTransferService::Result.new(spaces: 1, repos: 1, blobs: 0, failed_blobs: [{ 'space' => other, 'cid' => 'bafy' }])
    )

    expect { gate.check! }.not_to raise_error
    expect(migration.reload.missing_space_blobs).to eq([{ 'space' => other, 'cid' => 'bafy' }])
  end

  it 'lets a refusal of the new PDS through to the caller' do
    allow(goat).to receive(:list_spaces).with(:old).and_return([entry(other, '3c')])
    allow(goat).to receive(:list_spaces).with(:new).and_return([])
    allow(transfer).to receive(:transfer).and_raise(GoatService::SpaceImportRejectedError, 'InvalidRepoFile')

    expect { gate.check! }.to raise_error(GoatService::SpaceImportRejectedError)
  end
end
