# frozen_string_literal: true

require 'rails_helper'

# What the local atproto dev-env (docs/ATPROTO_DEV_ENV.md) needs from the app:
# handles with no DNS or well-known, and PDSes on plain http.
RSpec.describe GoatService, type: :service do
  describe '.handle_resolution_pds_hosts' do
    around do |example|
      original = ENV['HANDLE_RESOLUTION_PDS_HOSTS']
      example.run
    ensure
      ENV['HANDLE_RESOLUTION_PDS_HOSTS'] = original
    end

    it 'is the public hosts when unset' do
      ENV.delete('HANDLE_RESOLUTION_PDS_HOSTS')
      expect(described_class.handle_resolution_pds_hosts).to eq(GoatService::PUBLIC_PDS_HOSTS)
    end

    it 'puts configured hosts before the public ones' do
      ENV['HANDLE_RESOLUTION_PDS_HOSTS'] = ' http://localhost:2583 ,,http://localhost:2584'
      expect(described_class.handle_resolution_pds_hosts)
        .to eq(['http://localhost:2583', 'http://localhost:2584'] + GoatService::PUBLIC_PDS_HOSTS)
    end

    it 'resolves a handle through a configured host' do
      ENV['HANDLE_RESOLUTION_PDS_HOSTS'] = 'http://localhost:2583'
      resolver = instance_double(Resolv::DNS, close: nil)
      allow(Resolv::DNS).to receive(:new).and_return(resolver)
      allow(resolver).to receive(:timeouts=)
      allow(resolver).to receive(:getresources).and_return([])
      stub_request(:get, 'https://alice.test/.well-known/atproto-did').to_raise(SocketError)
      stub_request(:get, 'http://localhost:2583/xrpc/com.atproto.identity.resolveHandle?handle=alice.test')
        .to_return(status: 200, body: { did: 'did:plc:alice' }.to_json)

      expect(described_class.resolve_handle_to_did('alice.test')).to eq('did:plc:alice')
    end
  end

  describe 'minisky clients on an http:// PDS' do
    it 'speak plain http' do
      stub = stub_request(:get, 'http://localhost:2583/xrpc/com.atproto.server.describeServer')
             .to_return(status: 200, body: { did: 'did:web:localhost' }.to_json,
                        headers: { 'Content-Type' => 'application/json' })
      client = PdsClient.new('http://localhost:2583', 'alice.test', 'alice-pass')

      expect(client.get_request('com.atproto.server.describeServer', nil, auth: false))
        .to include('did' => 'did:web:localhost')
      expect(stub).to have_been_requested
    end
  end

  describe 'a localhost target PDS (MigrationsController#target_host_error)' do
    let(:controller) { MigrationsController.new }

    it 'is accepted in development' do
      allow(Rails.env).to receive(:development?).and_return(true)
      expect(controller.send(:target_host_error, 'http://localhost:2584', ['alice.test'])).to be_nil
    end

    it 'is refused elsewhere' do
      expect(controller.send(:target_host_error, 'http://localhost:2584', ['alice.test'])).to be_present
    end
  end
end
