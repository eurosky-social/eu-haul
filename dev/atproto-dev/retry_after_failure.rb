# EUR-735: a migration that fails before the PLC step, then the same move
# started again from the wizard. Goes through the real endpoints (the
# wizard's check_did_on_pds and POST /migrations), not straight to the model.
#
#   docker compose exec eurosky-web bin/rails runner dev/atproto-dev/retry_after_failure.rb bob
#
# SKIP_FIRST=1 starts at step 2 with the account an earlier failed move left;
# STOP_AFTER_FIRST=1 stops after step 1, to try the wizard by hand.
#
# 1. first move: runs to pending_plc, then is cancelled (as when the old PDS
#    cannot send the PLC code email)
# 2. what the wizard sees for the destination (reusable: eu-haul made it)
# 3. second move of the same account to the same destination, to the end: it
#    carries on with the account the first one left there

abort 'usage: bin/rails runner dev/atproto-dev/retry_after_failure.rb <fixture name, e.g. bob>' if ARGV.empty?

name = ARGV[0]
info = ENV.fetch('ATPROTO_DEV_INFO_URL', 'http://localhost:2589')
target_pds = ENV.fetch('ATPROTO_DEV_TARGET_PDS', 'http://localhost:2584')
app = ENV.fetch('APP_URL', 'http://localhost:3000')

fixture = JSON.parse(HTTParty.get("#{info}/fixtures").body)['accounts'].find { |a| a['handle'] == "#{name}.test" }
abort "no fixture #{name}.test at #{info}/fixtures" unless fixture
resolution = GoatService.resolve_handle(fixture['handle'])

def say(msg) = puts("#{Time.now.strftime('%T')} #{msg}")

# A browser session on the wizard page: its cookie and CSRF token
browser = lambda do
  page = HTTParty.get("#{app}/migrations/new")
  [page.headers['set-cookie'].to_s.split(';').first, page.body[/name="csrf-token" content="([^"]+)"/, 1]]
end

# What the wizard posts, with a fresh old-PDS session and the page's CSRF token
start_migration = lambda do
  session = JSON.parse(HTTParty.post("#{resolution[:pds_host]}/xrpc/com.atproto.server.createSession",
                                     body: { identifier: fixture['handle'], password: fixture['password'] }.to_json,
                                     headers: { 'Content-Type' => 'application/json' }).body)
  abort "login failed: #{session}" unless session['accessJwt']

  cookie, csrf = browser.call
  response = HTTParty.post("#{app}/migrations", follow_redirects: false,
    headers: { 'Cookie' => cookie, 'X-CSRF-Token' => csrf },
    body: {
      authenticity_token: csrf,
      migration: {
        email: fixture['email'], old_handle: fixture['handle'], new_handle: fixture['suggestedNewHandle'],
        new_pds_host: target_pds, old_access_token: session['accessJwt'], old_refresh_token: session['refreshJwt'],
        legal_consent: '1'
      }
    })
  token = response.headers['location'].to_s[%r{/migrate/(EURO-[A-Z0-9]+)}, 1]
  unless token
    errors = response.body.scan(/class="[^"]*(?:alert|error)[^"]*"[^>]*>\s*([^<]+)/).flatten.map(&:strip).reject(&:empty?)
    abort "create refused (#{response.code}): #{errors.uniq.join(' | ')}"
  end
  migration = Migration.find_by!(token: token)
  migration.verify_email!(migration.email_verification_token) || abort('email verification failed')
  say "#{token} started (#{migration.did} -> #{target_pds})"
  migration
end

run = lambda do |migration, until_plc:|
  plc_token_sent = false
  last = nil
  deadline = Time.now + 15.minutes
  loop do
    migration.reload
    state = "#{migration.status} #{migration.error_code} #{migration.last_error}".squeeze(' ').strip
    say("  #{state}") if state != last
    last = state
    return migration if migration.completed? || migration.failed?
    return migration if until_plc && migration.pending_plc?

    if migration.pending_plc? && !plc_token_sent && migration.progress_data['plc_token_requested_at']
      email = JSON.parse(HTTParty.get("#{info}/emails/latest", query: { to: fixture['email'] }).body)
      migration.set_plc_token(email['token'])
      migration.save!
      UpdatePlcJob.perform_later(migration.id)
      plc_token_sent = true
    end
    abort 'timed out' if Time.now > deadline
    sleep 2
  end
end

if ENV['SKIP_FIRST']
  first = Migration.where(did: resolution[:did]).order(created_at: :desc)
                   .find { |m| m == Migration.earlier_account_for(m.did, m.new_pds_host) }
  abort "no failed move of #{fixture['handle']} left an account to remove" unless first
  say "1. skipped: #{first.token} left the account (#{first.error_code})"
else
  say '1. first move, stopped before the PLC step'
  first = run.call(start_migration.call, until_plc: true)
  first.mark_failed!('Migration cancelled by user.', error_code: :cancelled)
  say "  #{first.token} cancelled at pending_plc"
end

exit if ENV['STOP_AFTER_FIRST']

say '2. the wizard checks the destination'
cookie, csrf = browser.call
check = HTTParty.post("#{app}/migrations/check_did_on_pds",
                      headers: { 'Content-Type' => 'application/json', 'Cookie' => cookie, 'X-CSRF-Token' => csrf },
                      body: { did: resolution[:did], pds_host: target_pds }.to_json)
say "  check_did_on_pds: #{check.body}"

say '3. same move again'
second = run.call(start_migration.call, until_plc: false)
say "  #{second.token} reused #{second.progress_data['account_reused_from'].inspect}; " \
    "#{first.token} now #{first.reload.progress_data.slice('account_handed_to').to_json}"
exit(second.completed? ? 0 : 1)
