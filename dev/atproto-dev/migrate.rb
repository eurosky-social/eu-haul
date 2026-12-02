# Run one fixture account through a full migration_out against the atproto
# dev network, skipping the wizard: what the create action would store, email
# verification, then the PLC token read back from the dev network's mail
# capture.
#
#   docker compose exec eurosky-web bin/rails runner dev/atproto-dev/migrate.rb alice
#
# Fixture accounts: http://localhost:2589/fixtures. Each runs once per dev
# network start: after it, the account lives on the target PDS.

abort 'usage: bin/rails runner dev/atproto-dev/migrate.rb <fixture name, e.g. alice>' if ARGV.empty?

name = ARGV[0]
info = ENV.fetch('ATPROTO_DEV_INFO_URL', 'http://localhost:2589')
target_pds = ENV.fetch('ATPROTO_DEV_TARGET_PDS', 'http://localhost:2584')

fixture = JSON.parse(HTTParty.get("#{info}/fixtures").body)['accounts'].find { |a| a['handle'] == "#{name}.test" }
abort "no fixture #{name}.test at #{info}/fixtures" unless fixture

resolution = GoatService.resolve_handle(fixture['handle'])
session = JSON.parse(HTTParty.post("#{resolution[:pds_host]}/xrpc/com.atproto.server.createSession",
                                   body: { identifier: fixture['handle'], password: fixture['password'] }.to_json,
                                   headers: { 'Content-Type' => 'application/json' }).body)
abort "login failed: #{session}" unless session['accessJwt']

migration = Migration.new(
  email: fixture['email'],
  old_handle: fixture['handle'],
  new_handle: fixture['suggestedNewHandle'],
  new_pds_host: target_pds,
  did: resolution[:did],
  old_pds_host: resolution[:pds_host],
  migration_type: 'migration_out',
  credentials_expires_at: 48.hours.from_now,
  progress_data: {}
)
migration.old_access_token = session['accessJwt']
migration.old_refresh_token = session['refreshJwt']
migration.password = SecureRandom.urlsafe_base64(16)
migration.save!
puts "#{migration.token} #{fixture['handle']} -> #{migration.new_handle} (#{migration.did})"
puts "status page: http://#{ENV.fetch('DOMAIN', 'localhost:3001')}/migrate/#{migration.token}"

migration.verify_email!(migration.reload.email_verification_token) || abort('email verification failed')

plc_token_sent = false
deadline = Time.now + 15.minutes
last_status = nil
loop do
  migration.reload
  if migration.status != last_status
    puts "#{Time.now.strftime('%T')} #{migration.status} #{migration.last_error}".strip
    last_status = migration.status
  end
  break if migration.completed? || migration.failed?

  if migration.pending_plc? && !plc_token_sent && migration.progress_data['plc_token_requested_at']
    email = JSON.parse(HTTParty.get("#{info}/emails/latest", query: { to: fixture['email'] }).body)
    puts "PLC token #{email['token']}"
    migration.set_plc_token(email['token'])
    migration.save!
    UpdatePlcJob.perform_later(migration.id)
    plc_token_sent = true
  end

  abort 'timed out' if Time.now > deadline
  sleep 2
end

summary = migration.progress_data.slice('blobs_total', 'blobs_completed', 'spaces_total', 'spaces_moved',
                                        'old_pds_deactivation_error')
puts summary.to_json
exit(migration.completed? ? 0 : 1)
