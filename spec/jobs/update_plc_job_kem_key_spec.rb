# frozen_string_literal: true

require 'rails_helper'

# A spaces-capable new PDS publishes its KEM key (#atproto_kem) through the
# recommended PLC credentials. UpdatePlcJob records whether the operation
# carries it; it never stops the migration over it, because the new PDS
# publishes a missing key itself once the account points there.
RSpec.describe UpdatePlcJob, 'KEM key check', type: :job do
  let(:migration) do
    Migration.create!(
      email: 'test@example.com',
      did: "did:plc:kem#{SecureRandom.hex(4)}",
      old_handle: 'test.old.example',
      old_pds_host: 'https://old.pds.example',
      new_handle: 'test.new.example',
      new_pds_host: 'https://new.pds.example',
      status: :pending_plc,
      progress_data: { 'destination_supports_spaces' => true }
    )
  end
  let(:op_path) { Rails.root.join('tmp', "unsigned-#{SecureRandom.hex(4)}.json").to_s }

  after { FileUtils.rm_f(op_path) }

  def write_op(verification_methods)
    File.write(op_path, { 'verificationMethods' => verification_methods }.to_json)
  end

  it 'records an operation that publishes the KEM key' do
    write_op('atproto' => 'did:key:zSign', 'atproto_kem' => 'did:key:zKem')

    described_class.new.send(:record_kem_key, migration, op_path)

    expect(migration.reload.progress_data['plc_operation_has_kem_key']).to be(true)
  end

  it 'records and logs an operation without it, without stopping' do
    write_op('atproto' => 'did:key:zSign')
    allow(Rails.logger).to receive(:warn)

    described_class.new.send(:record_kem_key, migration, op_path)

    expect(migration.reload.progress_data['plc_operation_has_kem_key']).to be(false)
    expect(migration).to be_pending_plc
    expect(Rails.logger).to have_received(:warn).with(/no atproto_kem key/)
  end

  it 'never raises over an unreadable operation file' do
    expect { described_class.new.send(:record_kem_key, migration, '/nonexistent/op.json') }.not_to raise_error
  end

  describe 'after submitting' do
    it 'records that the DID document lists the KEM key' do
      allow(GoatService).to receive(:plc_document_data)
        .and_return({ 'verificationMethods' => { 'atproto' => 'did:key:zSign', 'atproto_kem' => 'did:key:zKem' } })

      described_class.new.send(:record_published_kem_key, migration)

      expect(migration.reload.progress_data['plc_kem_key_published']).to be(true)
    end

    it 'logs an error when the operation carried the key and PLC does not list it' do
      migration.merge_progress!('plc_operation_has_kem_key' => true)
      allow(GoatService).to receive(:plc_document_data).and_return({ 'verificationMethods' => { 'atproto' => 'did:key:zSign' } })
      allow(Rails.logger).to receive(:error)

      described_class.new.send(:record_published_kem_key, migration)

      expect(migration.reload.progress_data['plc_kem_key_published']).to be(false)
      expect(Rails.logger).to have_received(:error).with(/has no #atproto_kem/)
    end

    it 'only notes it when the operation had no key (the new PDS publishes it later)' do
      migration.merge_progress!('plc_operation_has_kem_key' => false)
      allow(GoatService).to receive(:plc_document_data).and_return({ 'verificationMethods' => {} })
      allow(Rails.logger).to receive(:info)
      allow(Rails.logger).to receive(:error)

      described_class.new.send(:record_published_kem_key, migration)

      expect(Rails.logger).not_to have_received(:error)
      expect(Rails.logger).to have_received(:info).with(/publishes it after activation/)
    end

    it 'never raises when PLC cannot be read' do
      allow(GoatService).to receive(:plc_document_data).and_raise(GoatService::NetworkError, 'PLC answered 502')

      expect { described_class.new.send(:record_published_kem_key, migration) }.not_to raise_error
    end
  end

  describe 'when the new PDS refuses the KEM key' do
    let(:goat) { instance_double(GoatService) }

    before do
      write_op('atproto' => 'did:key:zSign', 'atproto_kem' => 'did:key:zKem')
      migration.set_password('pw')
      migration.set_plc_token('ABCDE-FGHIJ')
      migration.set_old_pds_tokens!(access_token: 'a', refresh_token: 'r')
      migration.set_rotation_key('rot')
      allow(GoatService).to receive(:new).and_return(goat)
      allow(goat).to receive(:get_recommended_plc_operation).and_return(op_path)
      allow(goat).to receive(:sign_plc_operation).and_return(op_path)
      allow(MigrationMailer).to receive_message_chain(:plc_token_failed, :deliver_later)
      allow(SpacesPlcGate).to receive(:new).and_return(instance_double(SpacesPlcGate, check!: nil))
    end

    ['Incorrect KEM key', 'Operation would remove the KEM key'].each do |answer|
      it "fails as plc_kem_key_rejected (#{answer}), before anything reached PLC" do
        allow(goat).to receive(:submit_plc_operation).and_raise(
          GoatService::GoatError, "Failed to submit PLC operation: 400 Bad Request: IncorrectKemKey: #{answer}"
        )

        expect { described_class.perform_now(migration.id) }.to raise_error(GoatService::GoatError)

        migration.reload
        expect(migration.error_code).to eq('plc_kem_key_rejected')
        expect(migration.progress_data['plc_operation_submitted_at']).to be_nil
        expect(MigrationErrorHelper.explain_error(migration)[:show_request_new_plc_token]).to be(true)
      end
    end
  end
end
