# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Spaces-only pass from the status page', type: :request do
  let(:did) { 'did:plc:rescuepage123' }
  let(:migration) do
    Migration.create!(
      email: 'test@example.com',
      did: did,
      old_handle: 'alice.eurosky.social',
      old_pds_host: 'https://old.pds.example',
      new_handle: 'alice.example.com',
      new_pds_host: 'https://new.pds.example',
      status: :completed
    ).tap { |m| m.update_columns(email_verified_at: Time.current, email_verification_token: nil) }
  end

  def session_ok(host)
    stub_request(:post, "#{host}/xrpc/com.atproto.server.createSession")
      .with(body: hash_including('identifier' => did))
      .to_return(status: 200, body: { accessJwt: "#{host}-a", refreshJwt: "#{host}-r" }.to_json,
                 headers: { 'Content-Type' => 'application/json' })
  end

  context 'with the spaces move on' do
    before { allow(EuroskyConfig).to receive(:move_spaces?).and_return(true) }

    it 'offers the form on a completed migration' do
      get "/migrate/#{migration.token}"

      expect(response.body).to include('Spaces left on old.pds.example?')
      expect(response.body).to include("/migrate/#{migration.token}/rescue_spaces")
    end

    # INF-141: a failed re-sync before activation must not go unnoticed
    it 'says when the re-sync before activation failed, with the form open' do
      migration.merge_progress!('spaces_resync_error' => 'com.atproto.space.getRepo: 502')

      get "/migrate/#{migration.token}"

      expect(response.body).to include('spaces-resync-failed')
      expect(response.body).to match(/<details id="spaces-rescue-section"[^>]*open/)
    end

    it 'says nothing about a re-sync that went through' do
      get "/migrate/#{migration.token}"

      expect(response.body).not_to include('spaces-resync-failed')
    end

    it 'signs in to both accounts, keeps only the sessions, and starts the pass' do
      session_ok('https://old.pds.example')
      session_ok('https://new.pds.example')

      post "/migrate/#{migration.token}/rescue_spaces", params: { old_password: 'old-pw', new_password: 'new-pw' }

      migration.reload
      expect(RescueSpacesJob).to have_been_enqueued.with(migration.id)
      expect(migration.has_old_pds_tokens?).to be(true)
      expect(migration.new_refresh_token).to eq('https://new.pds.example-r')
      expect(migration.password).to be_nil
      expect(migration.spaces_rescue_running?).to be(true)
    end

    it 'says which sign-in failed and starts nothing' do
      session_ok('https://old.pds.example')
      stub_request(:post, 'https://new.pds.example/xrpc/com.atproto.server.createSession')
        .to_return(status: 401, body: { error: 'AuthenticationRequired', message: 'Invalid identifier or password' }.to_json)

      post "/migrate/#{migration.token}/rescue_spaces", params: { old_password: 'old-pw', new_password: 'wrong' }

      expect(RescueSpacesJob).not_to have_been_enqueued
      expect(flash[:alert]).to include('https://new.pds.example', 'Invalid identifier or password')
    end

    it 'is not offered for a migration from before spaces went live' do
      migration.update_columns(created_at: Time.utc(2026, 11, 20))

      post "/migrate/#{migration.token}/rescue_spaces", params: { old_password: 'a', new_password: 'b' }

      expect(RescueSpacesJob).not_to have_been_enqueued
      expect(flash[:alert]).to eq(I18n.t('controllers.migrations.spaces_rescue_not_available'))
    end
  end

  it 'is not offered while the spaces move is off' do
    allow(EuroskyConfig).to receive(:move_spaces?).and_return(false)

    get "/migrate/#{migration.token}"

    expect(response.body).not_to include('spaces-rescue-section')
  end
end
