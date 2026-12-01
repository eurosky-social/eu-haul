# frozen_string_literal: true

require 'rails_helper'

# UpdatePlcJob signs nothing unless SpacesPlcGate lets the account through,
# whatever path led to it (e.g. a failed migration set back to pending_plc by
# a re-authentication).
RSpec.describe UpdatePlcJob, 'spaces gate', type: :job do
  let(:migration) do
    Migration.create!(
      email: 'test@example.com',
      did: "did:plc:gatejob#{SecureRandom.hex(4)}",
      old_handle: 'test.old.example',
      old_pds_host: 'https://old.pds.example',
      new_handle: 'test.new.example',
      new_pds_host: 'https://new.pds.example',
      status: :pending_plc
    )
  end
  let(:goat) { instance_double(GoatService) }
  let(:gate) { instance_double(SpacesPlcGate) }
  let(:op_path) { Rails.root.join('tmp', "gate-op-#{SecureRandom.hex(4)}.json").to_s }

  before do
    File.write(op_path, { 'rotationKeys' => [], 'verificationMethods' => { 'atproto' => 'did:key:z' } }.to_json)
    migration.set_password('pw')
    migration.set_plc_token('ABCDE-FGHIJ')
    migration.set_old_pds_tokens!(access_token: 'a', refresh_token: 'r')
    migration.set_rotation_key('rot')
    allow(GoatService).to receive(:new).and_return(goat)
    allow(goat).to receive(:get_recommended_plc_operation).and_return(op_path)
    allow(goat).to receive(:sign_plc_operation)
    allow(goat).to receive(:submit_plc_operation)
    allow(SpacesPlcGate).to receive(:new).with(migration, goat: goat).and_return(gate)
    allow(MigrationMailer).to receive_message_chain(:migration_failed, :deliver_later)
    allow(MigrationMailer).to receive_message_chain(:plc_token_failed, :deliver_later)
  end

  after { FileUtils.rm_f(op_path) }

  it 'checks the spaces before signing' do
    allow(goat).to receive(:sign_plc_operation).and_return(op_path)
    allow(GoatService).to receive(:plc_document_data).and_return({ 'verificationMethods' => {} })
    expect(gate).to receive(:check!).ordered
    expect(goat).to receive(:sign_plc_operation).ordered.and_return(op_path)

    described_class.perform_now(migration.id)
  end

  {
    SpacesPlcGate::SpacesNotMovedError.new('Spaces not moved yet: the account has 2 spaces') => 'spaces_not_moved',
    GoatService::SpacesCheckFailedError.new('Spaces check failed: 403') => 'spaces_check_failed',
    GoatService::SpacesUnsupportedError.new('MethodNotImplemented') => 'spaces_unsupported',
    GoatService::SpaceImportRejectedError.new('UnsupportedPolicy') => 'spaces_rejected'
  }.each do |error, code|
    it "stops as #{code} without signing or submitting" do
      allow(gate).to receive(:check!).and_raise(error)

      described_class.perform_now(migration.id)

      migration.reload
      expect(migration).to be_failed
      expect(migration.error_code).to eq(code)
      expect(goat).not_to have_received(:sign_plc_operation)
      expect(goat).not_to have_received(:submit_plc_operation)
      expect(migration.progress_data['plc_operation_submitted_at']).to be_nil
    end
  end

  it 'stops as a recoverable pre-submission failure when spaces stay out of sync' do
    allow(gate).to receive(:check!).and_raise(SpacesPlcGate::SpacesOutOfSyncError, 'Spaces not in sync: 1 spaces differ')

    expect { described_class.perform_now(migration.id) }.to raise_error(SpacesPlcGate::SpacesOutOfSyncError)

    migration.reload
    expect(migration.error_code).to eq('plc_pre_submission_failure')
    expect(goat).not_to have_received(:sign_plc_operation)
  end
end
