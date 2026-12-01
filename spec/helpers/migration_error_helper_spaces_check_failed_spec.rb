# frozen_string_literal: true

require 'rails_helper'

# GoatService#list_spaces fails closed: an answer that says neither "these
# spaces" nor "no spaces here" stops the migration as spaces_check_failed.
RSpec.describe MigrationErrorHelper, 'spaces_check_failed' do
  let(:message) { 'Spaces check failed: https://old.pds.example answered listSpaces with 403 Forbidden, ' \
                  "so it isn't known whether the account has spaces" }
  let(:migration) do
    Migration.create!(
      email: 'test@example.com',
      did: "did:plc:check#{SecureRandom.hex(4)}",
      old_handle: 'test.old.example',
      old_pds_host: 'https://old.pds.example',
      new_handle: 'test.new.example',
      new_pds_host: 'https://new.pds.example',
      status: :failed,
      last_error: message,
      error_code: 'spaces_check_failed'
    )
  end

  it 'recognises the message without an error code' do
    expect(described_class.detect_error_type(message)).to eq(:spaces_check_failed)
  end

  I18n.available_locales.each do |locale|
    it "explains it in #{locale}" do
      context = I18n.with_locale(locale) { described_class.explain_error(migration) }

      texts = [context[:title], context[:what_happened], context[:current_status], *context[:what_to_do]]
      expect(texts).to all(be_present)
      expect(texts.join(' ')).not_to match(/translation missing|%\{/i)
      expect(context[:what_happened]).to include('https://old.pds.example')
      expect(context[:what_to_do].last).to include(migration.token)
    end
  end
end
