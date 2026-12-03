# frozen_string_literal: true

require 'rails_helper'

# EUR-735: a move that fails before the PLC step leaves a deactivated account
# on the destination, with a password only eu-haul knows. Starting the same
# move again must carry on with that account instead of stopping on it.
RSpec.describe 'Moving again after a failure before the PLC step' do
  let(:did) { "did:plc:retry#{SecureRandom.hex(4)}" }
  let(:old_pds) { 'https://old.pds.example' }
  let(:new_pds) { 'https://new.pds.example' }

  def earlier_migration(**overrides)
    progress = { 'account_created_at' => 1.hour.ago.iso8601 }.merge(overrides.delete(:progress) || {})
    Migration.create!(
      email: 'alice@example.com', did: did,
      old_handle: 'alice.old.example', old_pds_host: old_pds,
      new_handle: 'alice.new.example', new_pds_host: new_pds,
      migration_type: 'migration_out', status: :failed, error_code: 'cancelled',
      password: 'generated-earlier', progress_data: progress,
      # the 48 hours are over, as they can be a day or more after the failure
      credentials_expires_at: 1.hour.ago, **overrides
    )
  end

  describe 'Migration.earlier_account_for' do
    it 'finds the failed move that created the account and still holds its password' do
      earlier = earlier_migration

      expect(Migration.earlier_account_for(did, new_pds)).to eq(earlier)
      expect(Migration.earlier_account_for(did, 'new.pds.example')).to eq(earlier)
      expect(Migration.earlier_account_for(did, "#{new_pds}/")).to eq(earlier)
    end

    it 'skips moves that did not get as far as creating the account' do
      earlier_migration.update!(progress_data: {})

      expect(Migration.earlier_account_for(did, new_pds)).to be_nil
    end

    it 'skips moves that submitted the PLC operation' do
      earlier_migration(progress: { 'plc_operation_submitted_at' => Time.current.iso8601 })

      expect(Migration.earlier_account_for(did, new_pds)).to be_nil
    end

    it 'skips moves whose password was cleared' do
      earlier_migration.update!(encrypted_password: nil)

      expect(Migration.earlier_account_for(did, new_pds)).to be_nil
    end

    it 'skips moves that already handed the account on' do
      earlier_migration(progress: { 'account_handed_to' => 'EURO-AAAAAAAAAAAAAAAA' })

      expect(Migration.earlier_account_for(did, new_pds)).to be_nil
    end

    it 'skips moves to another server' do
      earlier_migration

      expect(Migration.earlier_account_for(did, 'https://other.pds.example')).to be_nil
    end
  end

  describe 'POST /migrations/check_did_on_pds' do
    before do
      stub_request(:get, "#{new_pds}/xrpc/com.atproto.repo.describeRepo").with(query: { repo: did })
        .to_return(status: 400, body: { error: 'RepoDeactivated', message: "Repo has been deactivated: #{did}" }.to_json)
    end

    it 'says the deactivated account can be picked up, with its handle' do
      earlier_migration

      post '/migrations/check_did_on_pds', params: { did: did, pds_host: new_pds }, as: :json

      expect(JSON.parse(response.body)).to eq(
        'exists' => true, 'deactivated' => true, 'reusable' => true, 'handle' => 'alice.new.example'
      )
    end

    it 'says nothing more about an account eu-haul did not make' do
      post '/migrations/check_did_on_pds', params: { did: did, pds_host: new_pds }, as: :json

      expect(JSON.parse(response.body)).to eq('exists' => true, 'deactivated' => true)
    end
  end

  describe 'POST /migrations' do
    let(:params) do
      { migration: {
        email: 'alice@example.com', old_handle: 'alice.old.example', new_handle: 'alice2.new.example',
        new_pds_host: new_pds, old_access_token: 'old-access', old_refresh_token: 'old-refresh', legal_consent: '1'
      } }
    end

    before do
      allow(GoatService).to receive(:resolve_handle).with('alice.old.example')
        .and_return({ did: did, pds_host: old_pds })
      allow(GoatService).to receive(:same_pds?).and_return(false)
      allow_any_instance_of(MigrationsController).to receive(:target_host_error).and_return(nil)
      allow_any_instance_of(MigrationsController).to receive(:new_handle_domain_error).and_return(nil)
    end

    def stub_old_session(session_did)
      stub_request(:get, "#{old_pds}/xrpc/com.atproto.server.getSession")
        .with(headers: { 'Authorization' => 'Bearer old-access' })
        .to_return(status: 200, body: { did: session_did, handle: 'alice.old.example' }.to_json)
    end

    it 'carries on with the earlier account: its password and handle' do
      earlier = earlier_migration
      stub_old_session(did)

      expect { post '/migrations', params: params }.to change(Migration, :count).by(1)

      migration = Migration.order(:created_at).last
      expect(migration.password).to eq('generated-earlier')
      expect(migration.new_handle).to eq('alice.new.example')
      expect(migration.progress_data['account_reused_from']).to eq(earlier.token)

      earlier.reload
      expect(earlier.encrypted_password).to be_nil
      expect(earlier.progress_data['account_handed_to']).to eq(migration.token)
    end

    it "keeps the earlier password from a session that isn't the account's" do
      earlier = earlier_migration
      stub_old_session('did:plc:someoneelse')

      post '/migrations', params: params

      migration = Migration.order(:created_at).last
      expect(migration.password).not_to eq('generated-earlier')
      expect(migration.new_handle).to eq('alice2.new.example')
      expect(migration).not_to be_reusing_account
      expect(earlier.reload.created_account_password).to eq('generated-earlier')
    end

    it 'creates a new account as before when there is no earlier one' do
      post '/migrations', params: params

      migration = Migration.order(:created_at).last
      expect(migration).not_to be_reusing_account
      expect(migration.new_handle).to eq('alice2.new.example')
    end
  end

  describe 'POST /migrate/:token/retry' do
    it 'refuses to retry a move whose account a later one carries on with' do
      earlier = earlier_migration(progress: { 'account_handed_to' => 'EURO-BBBBBBBBBBBBBBBB' })

      post "/migrate/#{earlier.token}/retry"

      expect(earlier.reload).to be_failed
      expect(flash[:alert]).to include('EURO-BBBBBBBBBBBBBBBB')
    end
  end

  describe CreateAccountJob do
    let(:migration) do
      Migration.create!(
        email: 'alice@example.com', did: did,
        old_handle: 'alice.old.example', old_pds_host: old_pds,
        new_handle: 'alice.new.example', new_pds_host: new_pds,
        migration_type: 'migration_out', status: :pending_account, password: 'generated-earlier',
        progress_data: { 'account_reused_from' => 'EURO-CCCCCCCCCCCCCCCC' }
      )
    end
    let(:goat) { instance_double(GoatService) }

    before do
      allow(EuroskyConfig).to receive(:move_spaces?).and_return(true)
      allow(GoatService).to receive(:new).with(migration).and_return(goat)
      allow(goat).to receive(:login_old_pds)
      allow(goat).to receive(:login_new_pds)
      allow(goat).to receive(:get_new_pds_service_did).and_return('did:web:new.pds.example')
      allow(goat).to receive(:get_service_auth_token).and_return('service-auth')
      allow(goat).to receive(:create_account_on_new_pds)
      allow_any_instance_of(Migration).to receive(:advance_to_pending_repo!)
    end

    it 'logs in to the earlier account instead of creating one' do
      allow(goat).to receive(:check_account_exists_on_new_pds).and_return({ exists: true, deactivated: true })

      described_class.perform_now(migration.id)

      expect(goat).to have_received(:login_new_pds)
      expect(goat).not_to have_received(:create_account_on_new_pds)
      expect(migration.reload.progress_data['account_created_at']).to be_present
      expect(migration).not_to be_failed
    end

    it 'creates the account again when it is gone meanwhile' do
      allow(goat).to receive(:check_account_exists_on_new_pds).and_return({ exists: false })

      described_class.perform_now(migration.id)

      expect(goat).to have_received(:create_account_on_new_pds)
    end

    it 'stops on an account that is active' do
      allow(goat).to receive(:check_account_exists_on_new_pds).and_return({ exists: true, deactivated: false })

      described_class.perform_now(migration.id)

      expect(migration.reload).to be_failed
      expect(migration.error_code).to eq('account_exists')
      expect(goat).not_to have_received(:create_account_on_new_pds)
    end
  end
end
