# frozen_string_literal: true

require 'rails_helper'

# A new account's handle must be one name on one of the target's handle
# domains. Before this check, a stale domain list or a dotted name
# (alice.mu.social.eurosky.social) passed the wizard and only failed at
# createAccount, after the user had already verified their email.
RSpec.describe MigrationsController, type: :controller do
  describe '#new_handle_domain_error' do
    def migration(new_handle, old_handle: 'alice.bsky.social', new_pds_host: 'https://eurosky.social')
      Migration.new(old_handle: old_handle, new_handle: new_handle, new_pds_host: new_pds_host)
    end

    def error_for(migration)
      controller.send(:new_handle_domain_error, migration)
    end

    def describe_server(host = 'https://eurosky.social')
      "#{host}/xrpc/com.atproto.server.describeServer"
    end

    def stub_domains(domains, host: 'https://eurosky.social')
      stub_request(:get, describe_server(host))
        .to_return(status: 200, body: { availableUserDomains: domains }.to_json,
                   headers: { 'Content-Type' => 'application/json' })
    end

    it 'accepts a name on any of the target domains, not just the first' do
      stub_domains(['.eurosky.social', '.mu.social'])

      expect(error_for(migration('alice.eurosky.social'))).to be_nil
      expect(error_for(migration('alice.mu.social'))).to be_nil
    end

    it 'accepts a target given without scheme' do
      stub_domains(['.eurosky.social', '.mu.social'])

      expect(error_for(migration('alice.mu.social', new_pds_host: 'eurosky.social'))).to be_nil
    end

    it 'rejects a dotted name on a target domain' do
      stub_domains(['.eurosky.social', '.mu.social'])

      error = error_for(migration('alice.mu.social.eurosky.social'))
      expect(error).to include('alice.mu.social.eurosky.social')
      expect(error).to include('.eurosky.social, .mu.social')
    end

    it 'rejects a handle on a domain the target does not hand out' do
      stub_domains(['.oso.social'], host: 'https://pds.oso.social')

      expect(error_for(migration('alice.pds.oso.social', new_pds_host: 'https://pds.oso.social'))).to be_present
    end

    it 'accepts a kept custom-domain handle without asking the target' do
      allow(GoatService).to receive(:handle_matches_source_pds?).with('alice.example.com', when_unknown: false).and_return(false)

      expect(error_for(migration('alice.example.com', old_handle: 'alice.example.com'))).to be_nil
    end

    it 'refuses keeping a handle the old server owns' do
      allow(GoatService).to receive(:handle_matches_source_pds?)
        .with('iustitia100.latinsky.app', when_unknown: false).and_return(true)

      error = error_for(migration('iustitia100.latinsky.app', old_handle: 'iustitia100.latinsky.app'))
      expect(error).to include('iustitia100.latinsky.app belongs to your current server')
    end

    it 'refuses keeping a handle on a built-in server domain without asking anyone' do
      expect(GoatService).not_to receive(:handle_matches_source_pds?)

      expect(error_for(migration('alice.bsky.social', old_handle: 'alice.bsky.social'))).to be_present
    end

    it 'leaves the decision to createAccount when the target cannot be asked' do
      stub_request(:get, describe_server).to_return(status: 502)

      expect(error_for(migration('alice.mu.social.eurosky.social'))).to be_nil
      expect(error_for(migration('ab.eurosky.social'))).to be_nil
    end

    # A PDS refuses a name under 3 or over 18 characters on its own domains
    # ("Handle too short" / "Handle too long"). Such a handle is free, so it
    # passed every check and only failed at createAccount.
    it 'rejects a name too short for the target, saying the minimum' do
      stub_domains(['.eurosky.social', '.mu.social'])

      error = error_for(migration('ab.mu.social'))
      expect(error).to include('ab.mu.social is too short')
      expect(error).to include('before .mu.social needs at least 3 characters')
    end

    it 'rejects a name too long for the target, saying the maximum' do
      stub_domains(['.eurosky.social', '.mu.social'])

      error = error_for(migration("#{'a' * 19}.eurosky.social"))
      expect(error).to include('is too long')
      expect(error).to include('before .eurosky.social can have at most 18 characters')
    end

    it 'accepts the shortest and the longest name the target creates' do
      stub_domains(['.eurosky.social', '.mu.social'])

      expect(error_for(migration('abc.mu.social'))).to be_nil
      expect(error_for(migration("#{'a' * 18}.eurosky.social"))).to be_nil
    end

    it 'does not measure a kept custom-domain handle' do
      allow(GoatService).to receive(:handle_matches_source_pds?).with('ab.cd', when_unknown: false).and_return(false)

      expect(error_for(migration('ab.cd', old_handle: 'ab.cd'))).to be_nil
    end
  end

  # The wizard's handle step asks this before it lets the user continue
  describe 'POST #check_handle' do
    let(:pds) { 'https://eurosky.social' }

    before do
      stub_request(:get, "#{pds}/xrpc/com.atproto.server.describeServer")
        .to_return(status: 200, body: { availableUserDomains: ['.eurosky.social', '.mu.social'] }.to_json,
                   headers: { 'Content-Type' => 'application/json' })
      # Nobody has any of these handles
      allow(GoatService).to receive(:resolve_handle).and_raise(GoatService::HandleNotFoundError, 'not found')
      stub_request(:get, "#{pds}/xrpc/com.atproto.identity.resolveHandle")
        .with(query: hash_including({}))
        .to_return(status: 400, body: { error: 'InvalidRequest', message: 'Unable to resolve handle' }.to_json,
                   headers: { 'Content-Type' => 'application/json' })
    end

    def check(handle, pds_host: pds)
      post :check_handle, params: { handle: handle, pds_host: pds_host, did: 'did:plc:alice' }, as: :json
      JSON.parse(response.body)
    end

    it 'refuses a free handle whose name is too short, saying the minimum' do
      body = check('ab.eurosky.social')

      expect(response).to have_http_status(:unprocessable_entity)
      expect(body['error']).to include('ab.eurosky.social is too short')
      expect(body['error']).to include('at least 3 characters')
      expect(body).not_to have_key('available')
    end

    it 'refuses a free handle whose name is too long, saying the maximum' do
      body = check("#{'a' * 19}.mu.social")

      expect(response).to have_http_status(:unprocessable_entity)
      expect(body['error']).to include('at most 18 characters')
    end

    it 'does not ask anyone whether a too-short handle is taken' do
      expect(GoatService).not_to receive(:resolve_handle)

      check('ab.eurosky.social')
    end

    it 'reports a free handle of an allowed length as available' do
      expect(check('abc.eurosky.social')).to eq('available' => true)
      expect(check("#{'a' * 18}.mu.social")).to eq('available' => true)
      expect(response).to have_http_status(:ok)
    end

    it 'cleans the handle before measuring it' do
      expect(check(' @ABC.eurosky.social ')).to eq('available' => true)
    end

    it 'goes on to the availability check when the target cannot say its domains' do
      stub_request(:get, "#{pds}/xrpc/com.atproto.server.describeServer").to_return(status: 502)

      expect(check('ab.eurosky.social')).to eq('available' => true)
    end
  end
end
