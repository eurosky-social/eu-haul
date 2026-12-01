# frozen_string_literal: true

require 'rails_helper'

# The status page says what the spaces stage moved, and, returning to an
# existing account, which spaces the new PDS still holds from before.
RSpec.describe 'Status page spaces section', type: :request do
  let(:did) { 'did:plc:spacespage123' }
  let(:migration) do
    Migration.create!(
      email: 'test@example.com',
      did: did,
      old_handle: 'alice.eurosky.social',
      old_pds_host: 'https://eurosky.social',
      new_handle: 'alice.example.com',
      new_pds_host: 'https://pds.example.com',
      status: :pending_plc,
      progress_data: progress
    ).tap { |m| m.update_columns(email_verified_at: Time.current, email_verification_token: nil) }
  end

  context 'while the spaces move' do
    let(:progress) { { 'spaces_total' => 3 } }

    before { migration.update_columns(status: 'pending_spaces') }

    it 'says the spaces are moving' do
      get "/migrate/#{migration.token}"

      expect(response.body).to include('Moving your spaces')
      expect(response.body).to include('3 spaces: their settings')
    end
  end

  context 'after the spaces moved' do
    let(:progress) do
      { 'spaces_total' => 3, 'spaces_moved' => 3, 'space_blobs_moved' => 7,
        'spaces_completed_at' => Time.current.iso8601 }
    end

    it 'shows the counts' do
      get "/migrate/#{migration.token}"

      expect(response.body).to include('Spaces moved')
      expect(response.body).to include('<span id="spaces-moved">3</span>')
      expect(response.body).to include('<span id="space-files-moved">7</span>')
    end

    it 'puts them in the status JSON' do
      get "/migrations/#{migration.token}/status", headers: { 'Accept' => 'application/json' }

      json = JSON.parse(response.body)
      expect(json).to include('spaces_total' => 3, 'spaces_moved' => 3, 'space_blobs_moved' => 7)
    end
  end

  context 'without spaces' do
    let(:progress) { { 'spaces_total' => 0, 'spaces_checked_at' => Time.current.iso8601 } }

    it 'shows no spaces section' do
      get "/migrate/#{migration.token}"

      expect(response.body).not_to include('spaces-summary-section')
      expect(response.body).not_to include('Moving your spaces')
    end
  end

  context 'when the existing account on the new PDS has spaces the old one does not' do
    let(:progress) { { 'destination_only_spaces' => ["at:space/#{did}/com.example.forum/old"] } }

    it 'lists them' do
      get "/migrate/#{migration.token}"

      expect(response.body).to include('Spaces only on pds.example.com: 1')
      expect(response.body).to include("at:space/#{did}/com.example.forum/old")
    end
  end
end
