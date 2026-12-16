# frozen_string_literal: true

require 'rails_helper'

# The handle step checks the length of the name while it is typed, in the
# page's script. It can only do so with the limits and the messages the page
# hands it.
RSpec.describe "Wizard handle length check", type: :request do
  it 'gives the handle step the limits createAccount applies' do
    get '/migrations/new'

    expect(response).to have_http_status(:ok)
    expect(response.body).to include('const HANDLE_NAME_MIN_LENGTH = 3;')
    expect(response.body).to include('const HANDLE_NAME_MAX_LENGTH = 18;')
  end

  it 'gives it a message for each, with room for the limit and the domain' do
    get '/migrations/new'

    messages = I18n.t('migrations.js')
    expect(messages[:handle_name_too_short]).to include('{min}', '{domain}')
    expect(messages[:handle_name_too_long]).to include('{max}', '{domain}')
    expect(response.body).to include(messages[:handle_name_too_short].to_json)
    expect(response.body).to include(messages[:handle_name_too_long].to_json)
  end

  it 'has both messages, and the server-side ones, in every language' do
    I18n.available_locales.each do |locale|
      I18n.with_locale(locale) do
        js = I18n.t('migrations.js', fallback: false)
        expect(js[:handle_name_too_short]).to include('{min}', '{domain}'), "#{locale}: handle_name_too_short"
        expect(js[:handle_name_too_long]).to include('{max}', '{domain}'), "#{locale}: handle_name_too_long"

        server = I18n.t('controllers.migrations', fallback: false)
        expect(server[:new_handle_too_short]).to include('%{handle}', '%{min}', '%{domain}'), "#{locale}: new_handle_too_short"
        expect(server[:new_handle_too_long]).to include('%{handle}', '%{max}', '%{domain}'), "#{locale}: new_handle_too_long"
      end
    end
  end
end
