# GoatService - Core service for PDS migration operations
#
# This service uses minisky-based PDS clients and direct HTTP calls
# to handle account migration between Personal Data Servers (PDS).
#
# The service orchestrates the complex multi-step migration process:
# 1. Authentication to source and target PDS
# 2. Service auth token generation
# 3. Account creation on target PDS
# 4. Repository export/import (CAR files)
# 5. Blob transfer (images, videos, etc)
# 6. Preferences export/import
# 7. PLC directory updates (DID document)
# 8. Account activation/deactivation
#
# Usage:
#   service = GoatService.new(migration)
#   service.login_old_pds
#   car_path = service.export_repo
#   service.import_repo(car_path)
#
# Error Handling:
#   All methods raise specific exceptions on failure:
#   - AuthenticationError: Login or session failures
#   - NetworkError: HTTP/API communication failures (could not reach the network)
#   - HandleNotFoundError: the network answered and the handle does not exist
#   - RateLimitError: PDS rate-limiting (HTTP 429)
#   - QuotaExhaustedError: a RateLimitError whose window ends hours away
#     (the daily upload quota); not retried in place
#   - TimeoutError: Operations exceeding timeout limits
#   - GoatError: General operation failures
#
# Work Files:
#   All temporary files stored in: Rails.root/tmp/goat/{did}/
#   - account.{timestamp}.car (repository export)
#   - blobs/{cid} (blob downloads)
#   - prefs.json (preferences)
#   - plc_*.json (PLC operation files)
#
# Requirements:
#   - Migration model with required fields (did, handles, hosts, password)
#   - Network access to both source and target PDS
#   - PLC directory access for DID updates

require 'monitor'
require 'open3'
require 'net/http'
require 'resolv'
require 'openssl'
require 'base58'
require 'minisky'

# Bodyless POST for XRPC procedures that take no input
# (com.atproto.identity.requestPlcOperationSignature, activateAccount; not
# deactivateAccount, which has an input). Minisky's post_request always sends a body (an empty
# string) with Content-Type and Content-Length headers; proxies such as
# Cloudflare Tunnel re-frame that as Transfer-Encoding: chunked, and the
# reference PDS then rejects the call with "A request body was provided when
# none was expected" (bluesky-social/atproto#3267). Sending no body at all
# avoids the framing entirely.
module NoInputRequests
  def post_request_without_body(method, auth: default_auth_mode, headers: nil)
    check_access if auto_manage_tokens && auth == true

    request_headers = authentication_header(auth).merge(headers || {})
    request = Net::HTTP::Post.new(build_request_uri(method), request_headers)

    handle_response(make_request(request))
  end
end

# Minisky 0.5's make_request connects with TLS whatever the URL scheme, so an
# http:// PDS (the local atproto dev-env, see docs/ATPROTO_DEV_ENV.md) fails
# with "wrong version number". Honour the scheme instead.
module SchemeAwareRequests
  private

  def make_request(request)
    uri = request.uri
    Net::HTTP.start(uri.hostname, uri.port, use_ssl: uri.scheme == 'https') do |http|
      http.request(request)
    end
  end
end

# PdsClient: A programmatic minisky client that doesn't require a config file
# Used for password-based authentication (new PDS only)
class PdsClient
  include Minisky::Requests
  include NoInputRequests
  include SchemeAwareRequests

  attr_reader :host
  attr_accessor :config

  def initialize(host, identifier, password)
    @host = host
    @config = {
      'id' => identifier,
      'pass' => password
    }
  end

  def save_config
    # No-op: we don't persist config to disk
  end
end

# TokenPdsClient: A minisky client pre-authenticated with access/refresh tokens
# Used for old PDS where we store tokens instead of the user's password
class TokenPdsClient
  include Minisky::Requests
  include NoInputRequests
  include SchemeAwareRequests

  attr_reader :host
  attr_accessor :config

  def initialize(host, identifier, access_token:, refresh_token:, on_token_refresh: nil)
    @host = host
    @on_token_refresh = on_token_refresh
    @config = {
      'id' => identifier,
      'access_token' => access_token,
      'refresh_token' => refresh_token
    }
  end

  # Override minisky's check_access: when the access token is missing,
  # refresh using the stored refresh token instead of calling log_in
  # (which requires a password we don't have).
  def check_access
    if config['access_token'].nil?
      perform_token_refresh
    else
      super
    end
  end

  def save_config
    # Persist refreshed tokens back to the migration record
    @on_token_refresh&.call(config['access_token'], config['refresh_token'])
  end
end

class GoatService
  # Custom exceptions
  #
  # GoatError carries optional structured context alongside its message.
  # Without it a PDS 500 and a read timeout are both "a NetworkError with a
  # sentence in it", and counting one against the other means regexing log
  # lines - which is exactly what made the blob failures so hard to quantify.
  class GoatError < StandardError
    attr_reader :http_status, :cid, :phase, :body_snippet

    def initialize(message = nil, http_status: nil, cid: nil, phase: nil, body_snippet: nil)
      @http_status = http_status
      @cid = cid
      @phase = phase
      @body_snippet = body_snippet
      super(message)
    end
  end
  class AuthenticationError < GoatError; end
  class NetworkError < GoatError; end
  class TimeoutError < GoatError; end
  class RateLimitError < NetworkError  # Raised when PDS rate-limits our requests
    # retry_after: whole seconds to wait (from Retry-After or RateLimit-Reset).
    # reset_at: when the limit's window ends. limit / remaining: the
    # RateLimit-Limit and RateLimit-Remaining headers. Each is nil when the
    # PDS did not say.
    attr_reader :retry_after, :reset_at, :limit, :remaining

    def initialize(message = nil, retry_after: nil, reset_at: nil, limit: nil, remaining: nil, **context)
      @retry_after = retry_after
      @reset_at = reset_at
      @limit = limit
      @remaining = remaining
      super(message, **context)
    end

    # Seconds until the PDS accepts requests again; nil when it gave no time
    # or the time has already passed.
    def wait_seconds
      return (retry_after.to_i.positive? ? retry_after.to_i : nil) unless reset_at

      seconds = reset_at - Time.current
      seconds.positive? ? seconds : nil
    end
  end
  # A rate limit whose window ends too far away to wait out in place, such as
  # the reference PDS's 1,000 uploadBlob calls per account per day. Raised on
  # the first refusal; every further request until reset_at is refused too.
  class QuotaExhaustedError < RateLimitError; end
  class AccountExistsError < GoatError; end  # Raised when account already exists on target PDS
  class EmailTakenError < GoatError; end  # Raised when the email is already registered on the target PDS (not retryable)
  class InvalidInviteCodeError < GoatError; end  # Raised when invite code is invalid, expired, or already used
  class TwoFactorRequiredError < GoatError; end  # Raised when PDS requires email-based 2FA token
  class HandleNotFoundError < GoatError; end  # Raised when the network answered and the handle does not exist

  # atproto spaces (permissioned data)
  # The PDS does not implement spaces. xrpc_error: the error name it gave
  class SpacesUnsupportedError < GoatError
    attr_reader :xrpc_error

    def initialize(message = nil, xrpc_error: nil, **context)
      @xrpc_error = xrpc_error
      super(message, **context)
    end
  end
  # listSpaces failed in a way that says neither "these are the spaces" nor
  # "this PDS has no spaces". Moving on could leave spaces behind, and the
  # same question gets the same answer, so the migration stops.
  class SpacesCheckFailedError < GoatError; end
  class SpaceImportRejectedError < GoatError; end  # The new PDS refused space data for good; retrying won't help

  # A failed spaces call, with the XRPC error name the PDS gave (RepoNotFound, ...)
  class SpaceRequestError < NetworkError
    attr_reader :xrpc_error

    def initialize(message = nil, xrpc_error: nil, **context)
      @xrpc_error = xrpc_error
      super(message, **context)
    end
  end

  # Wall-clock budget for resolving a handle all the way to a PDS host.
  #
  # Every strategy carries its own timeout and, before this budget existed, they
  # simply stacked: one lookup_handle could spend ~49s walking DNS, well-known,
  # bsky.social, bsky.network and finally plc.directory, waiting out each timeout
  # in turn, before telling the user their handle was wrong.
  HANDLE_RESOLUTION_BUDGET = 10 # seconds

  # Ceiling for any single attempt; whatever is left of the budget shrinks it.
  HANDLE_RESOLUTION_ATTEMPT_TIMEOUT = 4 # seconds

  # Below this, an attempt is guaranteed to time out and would be miscounted as
  # a network failure - turning "handle does not exist" into "we are degraded".
  MIN_ATTEMPT_TIMEOUT = 0.25 # seconds

  # Public PDS instances tried as a last resort when resolving a handle.
  PUBLIC_PDS_HOSTS = ['https://bsky.social', 'https://bsky.network'].freeze

  # PDS hosts asked before the public ones, from HANDLE_RESOLUTION_PDS_HOSTS
  # (comma-separated URLs). For local networks whose handles have no DNS or
  # well-known, such as the atproto dev-env (alice.test); unset in production.
  def self.handle_resolution_pds_hosts
    extra = ENV.fetch('HANDLE_RESOLUTION_PDS_HOSTS', '').split(',').map(&:strip).reject(&:empty?)
    extra + PUBLIC_PDS_HOSTS
  end

  # Generous ceiling for a DID read from a remote well-known endpoint.
  MAX_DID_LENGTH = 256

  # Failures that mean "we could not reach the network", as opposed to "the
  # network answered and the handle does not exist". Net::OpenTimeout and
  # Net::ReadTimeout are both Timeout::Error, so they are covered.
  NETWORK_ERRORS = [
    SocketError,
    Resolv::ResolvError,
    Errno::ECONNREFUSED,
    Errno::EHOSTUNREACH,
    Errno::ENETUNREACH,
    Errno::ETIMEDOUT,
    Timeout::Error,
    HTTParty::Error,
    OpenSSL::SSL::SSLError
  ].freeze

  DEFAULT_TIMEOUT = 300 # 5 minutes

  # Failures that mean "the far side went quiet" rather than "the far side
  # said no". A stalled upload is the signature symptom of the PDS blob
  # handler wedging, so it is worth counting separately from an HTTP error.
  # Net::ReadTimeout and Net::OpenTimeout are both Timeout::Error.
  TIMEOUT_ERRORS = [Timeout::Error, Errno::ETIMEDOUT].freeze

  # Transient rejection of a no-input POST whose (empty) body got re-framed as
  # chunked by a proxy such as Cloudflare Tunnel (bluesky-social/atproto#3267).
  NO_INPUT_BODY_ERROR = /request body was provided when none was expected/i
  NO_INPUT_ATTEMPTS = 4

  # How many files this service uploads to the new PDS at once, across all the
  # threads of a transfer. For a file that a record already points to (every
  # file in a migration, because the repo is imported first) the reference PDS
  # copies the file in object storage while it holds the account's database
  # lock, and gives up waiting for that lock after five seconds. Five uploads
  # at once against slow storage made the later ones wait past that and fail
  # with 500 "database is locked". Downloads come from the other PDS and stay
  # parallel.
  UPLOAD_CONCURRENCY = 2

  attr_reader :migration, :work_dir, :logger

  def initialize(migration)
    @migration = migration
    @work_dir = Rails.root.join('tmp', 'goat', migration.did)
    @logger = Rails.logger
    # The threads of one transfer share the PDS clients and their single-use
    # refresh tokens, so only one of them may refresh at a time.
    @token_lock = Monitor.new
    @upload_slots = Concurrent::Semaphore.new(UPLOAD_CONCURRENCY)

    # Ensure work directory exists
    FileUtils.mkdir_p(@work_dir)
  end

  # Authentication Methods

  def login_old_pds
    logger.info("Logging in to old PDS: #{migration.old_pds_host}")

    # Create/retrieve minisky client (handles login automatically)
    old_pds_client

    logger.info("Successfully logged in to old PDS")
  rescue StandardError => e
    raise AuthenticationError, "Failed to login to old PDS: #{e.message}"
  end

  def login_new_pds
    logger.info("Logging in to new PDS: #{migration.new_pds_host}")

    # Create/retrieve minisky client (cached via ||= in new_pds_client)
    new_pds_client

    logger.info("Successfully logged in to new PDS")
  rescue RateLimitError
    raise  # Re-raise rate limit errors for proper retry handling
  rescue StandardError => e
    raise AuthenticationError, "Failed to login to new PDS: #{e.message}"
  end

  def logout_goat
    logger.debug("Clearing PDS sessions")
    clear_pds_clients
  end

  # Account Creation Methods

  def get_service_auth_token(new_pds_did)
    logger.info("Getting service auth token for PDS: #{new_pds_did}")

    # Must be logged in to old PDS first
    response = old_pds_client.get_request('com.atproto.server.getServiceAuth', {
      aud: new_pds_did,
      lxm: 'com.atproto.server.createAccount',
      exp: (Time.now.to_i + 3600)
    })

    token = response['token']
    raise GoatError, "Empty service auth token received" if token.nil? || token.empty?

    logger.info("Service auth token obtained")
    token
  rescue StandardError => e
    raise AuthenticationError, "Failed to get service auth token: #{e.message}"
  end

  def check_account_exists_on_new_pds
    logger.info("Checking if account already exists on new PDS")

    url = "#{migration.new_pds_host}/xrpc/com.atproto.repo.describeRepo"

    http_response = HTTParty.get(url, query: { repo: migration.did }, timeout: 30)
    response = JSON.parse(http_response.body) rescue {}

    if response['error'] == 'RepoDeactivated'
      logger.warn("Orphaned deactivated account found on new PDS")
      return { exists: true, deactivated: true }
    elsif response['did']
      logger.warn("Active account found on new PDS")
      return { exists: true, deactivated: false, handle: response['handle'] }
    else
      logger.info("No existing account found on new PDS")
      return { exists: false }
    end
  rescue => e
    logger.warn("Failed to check account existence: #{e.message}")
    return { exists: false }
  end

  def verify_existing_account_access
    logger.info("Verifying access to existing account on new PDS for migration_in")

    # Check if account exists
    account_status = check_account_exists_on_new_pds

    unless account_status[:exists]
      raise GoatError, "Account does not exist on target PDS. For migration_in (returning to existing PDS), " \
        "the account must already exist. DID: #{migration.did}, PDS: #{migration.new_pds_host}"
    end

    # Try to login - this will fail if password is wrong or account is inaccessible
    login_new_pds

    logger.info("Successfully verified access to existing account (deactivated: #{account_status[:deactivated]})")

    account_status
  rescue StandardError => e
    raise AuthenticationError, "Failed to verify access to existing account: #{e.message}"
  end

  def create_account_on_new_pds(service_auth_token)
    logger.info("Creating account on new PDS with existing DID")

    # Build request body
    body = {
      did: migration.did,
      handle: migration.new_handle,
      password: migration.password,
      email: migration.email
    }

    # Add invite code if present
    if migration.invite_code.present?
      logger.info("Including invite code for account creation")
      body[:inviteCode] = migration.invite_code
    end

    # Add hCaptcha verification code if present (for PDS gatekeeper captcha enforcement)
    hcaptcha_token = migration.progress_data&.dig('hcaptcha_token')
    if hcaptcha_token.present?
      logger.info("Including verificationCode for account creation (hCaptcha)")
      body[:verificationCode] = hcaptcha_token
    end

    # Use raw HTTParty - service auth token goes in Authorization header
    response = HTTParty.post(
      "#{migration.new_pds_host}/xrpc/com.atproto.server.createAccount",
      headers: {
        'Content-Type' => 'application/json',
        'Authorization' => "Bearer #{service_auth_token}"
      },
      body: body.to_json,
      timeout: 60
    )

    unless response.success?
      error_body = JSON.parse(response.body) rescue {}
      error_code = error_body['error'] || ''
      error_message = error_body['message'] || error_code || "HTTP #{response.code}"

      # Check if this is an invalid invite code error
      if error_code == 'InvalidInviteCode' || error_message.include?('InvalidInviteCode')
        raise InvalidInviteCodeError, "The invite code provided for #{migration.new_pds_host} is invalid, expired, or has already been used. " \
          "Please start a new migration with a valid invite code."
      end

      # Email already registered on the target: not retryable, the user has to
      # free the address there or migrate with a different one.
      if error_message.match?(/email already taken/i)
        raise EmailTakenError, "The email address #{migration.email} is already used by another account on #{migration.new_pds_host}."
      end

      # Check if this is an "AlreadyExists" error
      if error_message.include?("AlreadyExists") || error_message.include?("Repo already exists")
        # Check the status of the existing account
        account_status = check_account_exists_on_new_pds

        if account_status[:exists] && account_status[:deactivated] && migration.progress_data&.dig('account_created_at').present?
          # This migration already created that account on an earlier run of
          # CreateAccountJob (pipeline restarted). It is ours and was created
          # with the password we hold, so carry on instead of failing it as an
          # "orphaned account".
          logger.warn("Deactivated account for #{migration.did} on #{migration.new_pds_host} was created by this " \
                      "migration at #{migration.progress_data['account_created_at']}; treating as already created")
          return
        elsif account_status[:exists] && account_status[:deactivated]
          raise AccountExistsError, "Orphaned deactivated account exists on target PDS. " \
            "This is from a previous failed migration. To fix: delete the account from the PDS database " \
            "and retry the migration. DID: #{migration.did}, PDS: #{migration.new_pds_host}"
        elsif account_status[:exists]
          raise AccountExistsError, "Active account already exists on target PDS with handle: #{account_status[:handle]}. " \
            "Cannot migrate to an already active account. DID: #{migration.did}"
        end
      end

      raise GoatError, "Failed to create account on new PDS: #{error_message}"
    end

    # Validate that the created account has the correct DID
    parsed = JSON.parse(response.body) rescue {}
    if parsed['did'].present? && parsed['did'] != migration.did
      raise GoatError, "DID mismatch after account creation: expected #{migration.did}, " \
        "but PDS returned #{parsed['did']}. This is a critical error - the wrong account " \
        "may have been created. Contact the target PDS administrator."
    end

    logger.info("Account created on new PDS (DID verified: #{parsed['did']})")
  rescue AccountExistsError, InvalidInviteCodeError, EmailTakenError
    raise
  rescue StandardError => e
    raise GoatError, "Failed to create account on new PDS: #{e.message}"
  end

  # Rotation Key Methods

  def generate_rotation_key
    logger.info("Generating rotation key for account recovery")

    # Generate P-256 (prime256v1/secp256r1) key pair using OpenSSL
    ec_key = OpenSSL::PKey::EC.generate('prime256v1')

    # Get compressed public key (33 bytes: 1 byte prefix + 32 bytes X coordinate)
    public_point = ec_key.public_key.to_octet_string(:compressed)

    # Get private key as 32-byte scalar (zero-padded if needed)
    private_key_bn = ec_key.private_key
    private_key_bytes = private_key_bn.to_s(2).rjust(32, "\x00")

    # Encode public key as did:key with P-256 multicodec prefix
    # P-256 public key multicodec: 0x1200 (varint encoded as 0x80, 0x24)
    # See: https://github.com/multiformats/multicodec/blob/master/table.csv
    p256_public_prefix = [0x80, 0x24].pack('C*')
    public_key_with_prefix = p256_public_prefix + public_point
    public_multibase = 'z' + Base58.binary_to_base58(public_key_with_prefix, :bitcoin)
    public_key_did = "did:key:#{public_multibase}"

    # Encode private key in multibase format
    # P-256 private key multicodec: 0x1306 (varint encoded as 0x86, 0x26)
    p256_private_prefix = [0x86, 0x26].pack('C*')
    private_key_with_prefix = p256_private_prefix + private_key_bytes
    private_multibase = 'z' + Base58.binary_to_base58(private_key_with_prefix, :bitcoin)

    logger.info("Rotation key generated successfully")

    {
      private_key: private_multibase,
      public_key: public_key_did
    }
  rescue StandardError => e
    raise GoatError, "Failed to generate rotation key: #{e.message}"
  end

  def add_rotation_key_to_pds(public_key)
    logger.info("Adding rotation key to PDS account (highest priority)")

    # Get current recommended DID credentials from new PDS
    recommended = new_pds_client.get_request('com.atproto.identity.getRecommendedDidCredentials', {})

    # Add the new rotation key at the front (highest priority)
    rotation_keys = recommended['rotationKeys'] || []
    rotation_keys = [public_key] + rotation_keys.reject { |k| k == public_key }

    # Sign the PLC operation with updated rotation keys via the new PDS
    # Note: This requires the PDS to have signing authority
    signed_response = new_pds_client.post_request('com.atproto.identity.signPlcOperation', {
      rotationKeys: rotation_keys,
      alsoKnownAs: recommended['alsoKnownAs'],
      verificationMethods: recommended['verificationMethods'],
      services: recommended['services']
    })

    # Submit the signed operation to PLC
    new_pds_client.post_request('com.atproto.identity.submitPlcOperation', {
      operation: signed_response['operation']
    })

    logger.info("Rotation key added to PDS account")
  rescue StandardError => e
    raise GoatError, "Failed to add rotation key to PDS: #{e.message}"
  end

  # Repository Export/Import Methods

  def export_repo
    logger.info("Exporting repository from old PDS")

    filename = "account.#{Time.now.to_i}.car"
    car_path = work_dir.join(filename)

    # Get access token for direct API call (goat repo export has PLC resolution issues)
    # We'll use a direct curl call similar to the test script
    url = "#{migration.old_pds_host}/xrpc/com.atproto.sync.getRepo?did=#{migration.did}"

    # Reuse the minisky client's access token (created/cached by login_old_pds)
    login_old_pds
    access_token = fresh_access_token(old_pds_client)

    # Execute curl to download CAR file with progress and strict timeout
    # --max-time: hard timeout (300s = 5 min)
    # --connect-timeout: connection establishment timeout (30s)
    # --speed-limit/--speed-time: abort if speed drops below 1KB/s for 60s
    _stdout, _stderr, _status = execute_command(
      'curl', '-s', '-f',
      '--max-time', '600',           # Hard timeout: 10 minutes max
      '--connect-timeout', '30',      # Connection timeout: 30 seconds
      '--speed-limit', '1024',        # Minimum speed: 1 KB/s
      '--speed-time', '60',           # Abort if below speed-limit for 60s
      '-H', "Authorization: Bearer #{access_token}",
      url,
      '-o', car_path.to_s,
      timeout: 660  # Give curl slightly more time than --max-time
    )

    unless File.exist?(car_path) && File.size(car_path) > 0
      raise GoatError, "Repository export failed: file not created or empty"
    end

    file_size_mb = File.size(car_path).to_f / (1024 * 1024)
    logger.info("Repository exported to #{car_path} (#{file_size_mb.round(2)} MB)")

    car_path.to_s
  rescue StandardError => e
    raise GoatError, "Failed to export repository: #{e.message}"
  end

  def import_repo(car_path)
    logger.info("Importing repository to new PDS")

    unless File.exist?(car_path)
      raise GoatError, "CAR file not found: #{car_path}"
    end

    # Ensure we're logged in to new PDS
    login_new_pds

    # Get access token from minisky client
    access_token = new_pds_client.user.access_token

    # Binary upload requires HTTParty since minisky/PDS client is JSON-focused
    response = HTTParty.post(
      "#{migration.new_pds_host}/xrpc/com.atproto.repo.importRepo",
      headers: {
        'Content-Type' => 'application/vnd.ipld.car',
        'Authorization' => "Bearer #{access_token}"
      },
      body: File.binread(car_path),
      timeout: 600  # 10 minutes for large repos
    )

    unless response.success?
      error_body = JSON.parse(response.body) rescue {}
      error_message = error_body['message'] || error_body['error'] || "HTTP #{response.code}"
      raise GoatError, "Repository import failed: #{error_message}"
    end

    logger.info("Repository imported successfully")
  rescue StandardError => e
    raise GoatError, "Failed to import repository: #{e.message}"
  end

  # Convert legacy blob format in CAR file if needed
  # Returns path to converted CAR file, or original if no conversion needed
  def convert_legacy_blobs_if_needed(car_path)
    converter = LegacyBlobConverterService.new(migration)
    converter.convert_if_needed(car_path)
  rescue LegacyBlobConverterService::ConversionError => e
    # Log conversion error but don't fail the migration
    # The user can retry with CONVERT_LEGACY_BLOBS=false if needed
    logger.error("Legacy blob conversion failed: #{e.message}")
    raise GoatError, "Failed to convert legacy blobs: #{e.message}"
  end

  # Blob Methods

  def list_blobs(cursor = nil)
    with_rate_limit_retry('list_blobs') do
      list_blobs_request(cursor)
    end
  end

  def list_blobs_request(cursor = nil)
    logger.info("Listing blobs for DID: #{migration.did}")

    url = "#{migration.old_pds_host}/xrpc/com.atproto.sync.listBlobs?did=#{migration.did}"
    url += "&cursor=#{cursor}" if cursor

    # com.atproto.sync.listBlobs is normally public, but a PDS stops serving a
    # repo's sync data once the account is deactivated (RepoDeactivated) — which
    # is the state the old PDS is in when a user retries missing blobs after the
    # migration has finished. The PDS still serves a deactivated repo to the
    # authenticated *owner* (or an admin), so we attach the owner's Bearer token
    # when it's available. Best-effort: falls back to an unauthenticated request
    # (the old PDS is still active during the normal migration).
    response = HTTParty.get(
      url,
      headers: old_pds_read_headers('Accept' => 'application/json'),
      timeout: 30
    )

    unless response.success?
      # Check for rate-limiting
      if response.code == 429
        logger.warn("Rate limit hit while listing blobs: #{response.code} #{response.message}")
        raise rate_limit_error("PDS rate limit exceeded while listing blobs: #{response.code} #{response.message}",
                               response.headers)
      end

      raise NetworkError, "Failed to list blobs: #{response.code} #{response.message}"
    end

    parsed = JSON.parse(response.body)
    logger.info("Found #{parsed['cids']&.length || 0} blobs")

    parsed
  rescue JSON::ParserError => e
    raise GoatError, "Failed to parse blob list response: #{e.message}"
  rescue RateLimitError
    raise  # Re-raise rate limit errors
  rescue StandardError => e
    raise NetworkError, "Failed to list blobs: #{e.message}"
  end

  # Version string the target PDS reports at /xrpc/_health.
  #
  # Recorded against every blob pass so a change in transfer behaviour can be
  # tied to a PDS upgrade rather than guessed at. The endpoint is public,
  # unauthenticated and cheap. Memoised per service instance, and never fatal:
  # an unreachable health endpoint costs a label, not a migration.
  def target_pds_version
    return @target_pds_version if defined?(@target_pds_version)

    @target_pds_version = begin
      response = HTTParty.get("#{migration.new_pds_host}/xrpc/_health", timeout: 5)
      body = response.success? ? response.parsed_response : nil
      body.is_a?(Hash) ? body['version'].presence : nil
    rescue StandardError => e
      logger.debug("Could not read PDS version from #{migration.new_pds_host}: #{e.message}")
      nil
    end
  end

  def download_blob(cid)
    with_rate_limit_retry("download_blob(#{cid})") do
      download_blob_request(cid)
    end
  end

  def download_blob_request(cid)
    logger.info("Downloading blob: #{cid}")

    blob_path = work_dir.join("blobs", cid)
    FileUtils.mkdir_p(blob_path.dirname)

    url = "#{migration.old_pds_host}/xrpc/com.atproto.sync.getBlob?did=#{migration.did}&cid=#{cid}"
    uri = URI(url)

    # Stream directly to disk to avoid loading entire blob into memory.
    # Net::HTTP's block form lets us check the status before reading the body.
    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl = (uri.scheme == 'https')
    http.read_timeout = 300
    http.open_timeout = 30

    # A token the old PDS turns down is refreshed once and the read repeated.
    2.times do |attempt|
      request = Net::HTTP::Get.new(uri)

      # com.atproto.sync.getBlob is normally public, but a deactivated repo is only
      # served to the authenticated owner (or admin). Attach the owner's Bearer
      # token when available so retrying missing blobs works even after the old
      # PDS has been deactivated (the normal migration runs while it's still
      # active, where the header is simply ignored/optional).
      headers = old_pds_read_headers
      headers.each { |k, v| request[k] = v }
      token_rejected = false

      http.request(request) do |response|
        unless response.is_a?(Net::HTTPSuccess)
          if attempt.zero? && headers.key?('Authorization') && token_rejected?(response)
            token_rejected = true
            next
          end

          if response.code.to_i == 429
            logger.warn("Rate limit hit while downloading blob #{cid}: #{response.code} #{response.message}")
            raise rate_limit_error("PDS rate limit exceeded while downloading blob: #{response.code} #{response.message}",
                                   response, http_status: 429, cid: cid, phase: :download)
          end

          raise NetworkError.new("Failed to download blob: #{response.code} #{response.message}",
                                 http_status: response.code.to_i, cid: cid, phase: :download)
        end

        File.open(blob_path, 'wb') do |file|
          response.read_body { |chunk| file.write(chunk) }
        end
      end

      break unless token_rejected

      logger.info("Old PDS turned down the access token while downloading blob #{cid}; refreshing it and retrying once")
      refresh_rejected_token(old_pds_client, headers['Authorization'].delete_prefix('Bearer '))
    end

    file_size_kb = File.size(blob_path).to_f / 1024
    logger.info("Blob downloaded: #{blob_path} (#{file_size_kb.round(2)} KB)")

    blob_path.to_s
  rescue GoatError
    # Already classified above. Re-wrapping would bury the status code and
    # double the "Failed to download blob:" prefix in the message.
    raise
  rescue *TIMEOUT_ERRORS => e
    raise TimeoutError.new("Failed to download blob #{cid}: #{e.class}: #{e.message}",
                           cid: cid, phase: :download)
  rescue StandardError => e
    raise NetworkError.new("Failed to download blob #{cid}: #{e.message}", cid: cid, phase: :download)
  end

  def upload_blob(blob_path)
    # See UPLOAD_CONCURRENCY. upload_blob_request must not call back into
    # here: a thread holding a slot would wait for one forever.
    @upload_slots.acquire
    begin
      with_rate_limit_retry("upload_blob(#{blob_path})") do
        upload_blob_request(blob_path)
      end
    ensure
      @upload_slots.release
    end
  end

  def upload_blob_request(blob_path)
    logger.info("Uploading blob: #{blob_path}")

    # Blobs are stored on disk under their CID, both in the migration work dir
    # and in the backup bundle, so this identifies the blob in any error.
    blob_cid = File.basename(blob_path.to_s)

    unless File.exist?(blob_path)
      raise GoatError.new("Blob file not found: #{blob_path}", cid: blob_cid, phase: :upload)
    end

    uri = URI("#{migration.new_pds_host}/xrpc/com.atproto.repo.uploadBlob")

    access_token = fresh_access_token(new_pds_client)
    response = post_blob_file(uri, blob_path, access_token)

    if token_rejected?(response)
      logger.info("New PDS turned down the access token (#{response.code}); refreshing it and retrying once")
      access_token = refresh_rejected_token(new_pds_client, access_token)
      response = post_blob_file(uri, blob_path, access_token)
    end

    unless response.is_a?(Net::HTTPSuccess)
      # Check for rate-limiting
      if response.code.to_i == 429
        logger.warn("Rate limit hit while uploading blob: #{response.code} #{response.message}")
        raise rate_limit_error("PDS rate limit exceeded while uploading blob: #{response.code} #{response.message}",
                               response, http_status: 429, cid: blob_cid, phase: :upload)
      end

      # Include the start of the body: the PDS' error name/message is the only
      # clue its operators get (a bare "500 Internal Server Error" is not).
      body_snippet = response.body.to_s.gsub(/\s+/, ' ').strip[0, 200]
      detail = body_snippet.empty? ? '' : " - #{body_snippet}"
      raise NetworkError.new("Failed to upload blob: #{response.code} #{response.message}#{detail}",
                             http_status: response.code.to_i, cid: blob_cid, phase: :upload,
                             body_snippet: body_snippet.presence)
    end

    parsed = JSON.parse(response.body)
    logger.info("Blob uploaded successfully: #{parsed['blob']['ref']['$link']}")

    parsed
  rescue JSON::ParserError => e
    raise GoatError.new("Failed to parse upload response: #{e.message}", cid: blob_cid, phase: :upload)
  rescue GoatError
    # Already classified above. Re-wrapping would bury the status code and
    # double the "Failed to upload blob:" prefix in the message.
    raise
  rescue *TIMEOUT_ERRORS => e
    # The upload stalling until the timeout - rather than being refused - is
    # what a wedged PDS blob handler looks like from this side.
    raise TimeoutError.new("Failed to upload blob: #{e.class}: #{e.message}",
                           cid: blob_cid, phase: :upload)
  rescue StandardError => e
    raise NetworkError.new("Failed to upload blob: #{e.message}", cid: blob_cid, phase: :upload)
  end

  # Stream one file from disk to uploadBlob, so the blob is never held in memory.
  def post_blob_file(uri, blob_path, access_token)
    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl = (uri.scheme == 'https')
    http.read_timeout = 300
    http.open_timeout = 30

    request = Net::HTTP::Post.new(uri)
    request['Authorization'] = "Bearer #{access_token}"
    request['Content-Type'] = 'application/octet-stream'
    request['Content-Length'] = File.size(blob_path).to_s

    File.open(blob_path, 'rb') do |file|
      request.body_stream = file
      http.request(request)
    end
  end

  # Space Methods
  #
  # A spaces-capable PDS keeps an account's permissioned data apart from its
  # public repo: one space repo per (account, space), and, for each space the
  # account runs, the space's settings ("space meta": policy, member list,
  # writer set). None of it is in the public repo export or the public blob
  # listing, and every call needs the account's own session. See the atproto
  # spaces spec, "Account migration".

  SPACE_ARCHIVE_TYPE = 'application/vnd.dasl.star'
  SPACE_LIST_LIMIT = 100 # listSpaces maximum
  SPACE_BLOB_LIST_LIMIT = 1000 # space.listBlobs maximum

  # Errors with which the new PDS refuses space data. They come from the data
  # itself, so the same import would fail again.
  SPACE_IMPORT_REJECTIONS = %w[
    UnsupportedPolicy InvalidSpaceMeta InvalidRepoFile RepoMismatch NotAuthorized SpaceNotFound
  ].freeze

  LIST_SPACES_NSID = 'com.atproto.space.listSpaces'

  # A method no PDS has. A PDS without spaces answers listSpaces exactly as
  # it answers this one, whatever that answer is: 501 MethodNotImplemented
  # from the reference PDS's AppView, 400 "No service configured" from a
  # reference PDS without one, a plain 404 from other implementations.
  SPACE_PROBE_NSID = 'com.atproto.space.euhaulUnknownMethodProbe'

  # XRPC error names for "no such method"
  SPACE_UNKNOWN_METHOD_ERRORS = %w[MethodNotImplemented XRPCNotSupported].freeze

  # Every space the account has written to or runs, on the old (:old) or new
  # (:new) PDS, as listSpaces returns them ({ 'space' => 'at:space/...', ... }).
  #
  # A spaces-capable PDS answers an account's own full-access session with a
  # 200, so any other answer to the first page is checked before it counts
  # as "no spaces" (spaces_unsupported?). Fails closed:
  # - SpacesUnsupportedError: the PDS answers listSpaces like a method it
  #   doesn't have, and the session works there
  # - SpacesCheckFailedError: any other client error
  # - SpaceRequestError / RateLimitError / TimeoutError: a server or network
  #   failure, a token refused even after a refresh; retried by the caller
  # Records the outcome in progress_data["spaces_check_<side>"].
  def list_spaces(side)
    spaces = []
    cursor = nil
    loop do
      params = { limit: SPACE_LIST_LIMIT }
      params[:cursor] = cursor if cursor
      body = cursor ? space_get_json(side, LIST_SPACES_NSID, params) : first_spaces_page(side, params)
      page = Array(body['spaces'])
      spaces.concat(page)
      cursor = body['cursor']
      break if cursor.blank? || page.empty?
    end
    record_spaces_check(side, 'listed')
    spaces
  end

  # The settings archive of a space the account runs (old PDS)
  def export_space_meta(space)
    space_download(:old, 'com.atproto.space.exportSpaceMeta', { space: space },
                   space_work_path(space, 'meta.star'))
  end

  def import_space_meta(archive_path)
    space_upload(:new, 'com.atproto.space.importSpaceMeta', archive_path)
  end

  # The account's own repo in a space (old PDS), or nil when it has none -
  # e.g. the authority of a space it never wrote to itself
  def export_space_repo(space)
    space_download(:old, 'com.atproto.space.getRepo', { space: space, repo: migration.did },
                   space_work_path(space, 'repo.star'))
  rescue SpaceRequestError => e
    raise unless e.xrpc_error == 'RepoNotFound'

    nil
  end

  def import_space_repo(archive_path)
    space_upload(:new, 'com.atproto.space.importRepo', archive_path)
  end

  # CIDs of the files the account's repo in a space references (old PDS)
  def list_space_blobs(space)
    cids = []
    cursor = nil
    loop do
      params = { space: space, repo: migration.did, limit: SPACE_BLOB_LIST_LIMIT }
      params[:cursor] = cursor if cursor
      body = space_get_json(:old, 'com.atproto.space.listBlobs', params)
      page = Array(body['cids'])
      cids.concat(page)
      cursor = body['cursor']
      break if cursor.blank? || page.empty?
    end
    cids
  end

  # Downloads a space file from the old PDS. Saved under its CID, so
  # upload_blob can put it on the new PDS like any other file.
  def download_space_blob(space, cid)
    space_download(:old, 'com.atproto.space.getBlob', { space: space, repo: migration.did, cid: cid },
                   work_dir.join('space_blobs', cid))
  end

  # Authority DID of a space ref. Released PDSes (0.6.0) write
  # at:space/<authority>/<type>/<skey>; the alpha branch wrote
  # at://<authority>/space/<type>/<skey>, still read so a ref from an older
  # PDS isn't taken for someone else's space.
  def self.space_authority(space)
    ref = space.to_s
    ref[%r{\Aat:space/(did:[^/]+)/}, 1] || ref[%r{\Aat://(did:[^/]+)/space/}, 1]
  end

  # Preferences Methods

  def export_preferences
    logger.info("Exporting preferences from old PDS")

    # Must be logged in to old PDS
    login_old_pds

    prefs_path = work_dir.join("prefs.json")

    # Get preferences via PDS client
    response = old_pds_client.get_request('app.bsky.actor.getPreferences', {})

    File.write(prefs_path, response.to_json)

    logger.info("Preferences exported to #{prefs_path}")
    prefs_path.to_s
  rescue StandardError => e
    raise GoatError, "Failed to export preferences: #{e.message}"
  end

  def import_preferences(prefs_path)
    logger.info("Importing preferences to new PDS")

    unless File.exist?(prefs_path)
      raise GoatError, "Preferences file not found: #{prefs_path}"
    end

    # Must be logged in to new PDS
    login_new_pds

    # Read preferences from file
    prefs_data = JSON.parse(File.read(prefs_path))

    # Import preferences via PDS client
    new_pds_client.post_request('app.bsky.actor.putPreferences', {
      preferences: prefs_data['preferences']
    })

    logger.info("Preferences imported successfully")
  rescue StandardError => e
    raise GoatError, "Failed to import preferences: #{e.message}"
  end

  # PLC Methods

  def request_plc_token
    logger.info("Requesting PLC token from old PDS")

    # Must be logged in to old PDS
    login_old_pds

    # Request PLC operation signature token via email.
    # No-input procedure: send a bodyless POST and retry the transient
    # body-framing rejection some proxies provoke (see post_no_input).
    post_no_input(old_pds_client, 'com.atproto.identity.requestPlcOperationSignature')

    logger.info("PLC token requested (check email or logs)")

    # In a real scenario, we'd need to extract token from email or logs
    # For now, this returns nil and the token must be provided separately
    nil
  rescue StandardError => e
    raise GoatError, "Failed to request PLC token: #{e.message}"
  end

  def get_recommended_plc_operation
    logger.info("Getting recommended PLC operation parameters")

    # Must be logged in to new PDS
    login_new_pds

    plc_recommended_path = work_dir.join("plc_recommended.json")

    # Get recommended DID credentials from new PDS via PDS client
    response = new_pds_client.get_request('com.atproto.identity.getRecommendedDidCredentials', {})

    File.write(plc_recommended_path, response.to_json)

    logger.info("PLC recommended parameters saved to #{plc_recommended_path}")

    # Copy to unsigned for editing
    plc_unsigned_path = work_dir.join("plc_unsigned.json")
    FileUtils.cp(plc_recommended_path, plc_unsigned_path)

    plc_unsigned_path.to_s
  rescue RateLimitError
    raise  # Re-raise rate limit errors for proper retry handling
  rescue StandardError => e
    raise GoatError, "Failed to get recommended PLC operation: #{e.message}"
  end

  def sign_plc_operation(unsigned_op_path, token)
    logger.info("Signing PLC operation")

    unless File.exist?(unsigned_op_path)
      raise GoatError, "Unsigned PLC operation file not found: #{unsigned_op_path}"
    end

    if token.nil? || token.empty?
      raise GoatError, "PLC token is required for signing"
    end

    # Must be logged in to old PDS for signing
    login_old_pds

    plc_signed_path = work_dir.join("plc_signed.json")

    # Read unsigned operation
    unsigned_op = JSON.parse(File.read(unsigned_op_path))

    # Sign PLC operation via old PDS using the email token
    response = old_pds_client.post_request('com.atproto.identity.signPlcOperation', {
      token: token,
      rotationKeys: unsigned_op['rotationKeys'],
      alsoKnownAs: unsigned_op['alsoKnownAs'],
      verificationMethods: unsigned_op['verificationMethods'],
      services: unsigned_op['services']
    })

    File.write(plc_signed_path, response.to_json)

    logger.info("PLC operation signed and saved to #{plc_signed_path}")
    plc_signed_path.to_s
  rescue StandardError => e
    raise GoatError, "Failed to sign PLC operation: #{e.message}"
  end

  def submit_plc_operation(signed_op_path)
    logger.info("Submitting PLC operation")

    unless File.exist?(signed_op_path)
      raise GoatError, "Signed PLC operation file not found: #{signed_op_path}"
    end

    # Must be logged in to new PDS for submission
    login_new_pds

    # Read signed operation
    signed_op = JSON.parse(File.read(signed_op_path))

    # Submit PLC operation via new PDS
    new_pds_client.post_request('com.atproto.identity.submitPlcOperation', {
      operation: signed_op['operation']
    })

    logger.info("PLC operation submitted successfully")
  rescue StandardError => e
    raise GoatError, "Failed to submit PLC operation: #{e.message}"
  end

  # Account Status Methods

  def activate_account
    logger.info("Activating account on new PDS")

    # Must be logged in to new PDS
    login_new_pds

    # Activate account via PDS client (no request body expected)
    post_no_input(new_pds_client, 'com.atproto.server.activateAccount')

    logger.info("Account activated on new PDS")
  rescue StandardError => e
    raise GoatError, "Failed to activate account: #{e.message}"
  end

  def deactivate_account
    logger.info("Deactivating account on old PDS")

    # Must be logged in to old PDS
    login_old_pds

    # Unlike activateAccount, deactivateAccount has an input (an optional
    # deleteAfter), so it is a JSON procedure: since 0.6.0 the PDS refuses it
    # without a JSON body, both bodyless ("A request body is expected") and
    # form-encoded ("Wrong request encoding"). Send an empty object (INF-151).
    old_pds_client.post_request('com.atproto.server.deactivateAccount', {})

    logger.info("Account deactivated on old PDS")
  rescue StandardError => e
    raise GoatError, "Failed to deactivate account: #{e.message}"
  end

  def get_account_status
    logger.info("Getting account status")

    # Get account status via PDS client
    response = new_pds_client.get_request('com.atproto.server.checkAccountStatus', {})

    logger.info("Account status retrieved")
    response
  rescue StandardError => e
    raise GoatError, "Failed to get account status: #{e.message}"
  end

  # List missing blobs on the new PDS, with optional pagination.
  # Returns a hash with 'blobs' (array of {cid:...} hashes) and optional 'cursor'.
  def check_missing_blobs(cursor: nil, limit: 100)
    logger.info("Checking for missing blobs (cursor: #{cursor}, limit: #{limit})")

    params = { limit: limit }
    params[:cursor] = cursor if cursor

    response = new_pds_client.get_request('com.atproto.repo.listMissingBlobs', params)

    logger.info("Missing blobs check completed")
    response
  rescue StandardError => e
    raise GoatError, "Failed to check missing blobs: #{e.message}"
  end

  # The CIDs the new PDS still has to receive, as a Set, or nil when it cannot
  # say reliably (then the caller must send every file, as before).
  #
  # Sending only these spares the per-account upload quota: a restarted or
  # retried transfer used to re-upload every file, each upload counting
  # against bsky.social's 1,000 a day whether or not the PDS already had it.
  #
  # listMissingBlobs is checked against checkAccountStatus. On the reference
  # PDS expectedBlobs counts the files records point to and importedBlobs the
  # files stored, so expected - imported files at least must be listed. Files
  # stored without a record pointing to them count as imported, so the list
  # may be longer, never shorter. A PDS reporting no expected files at all is
  # not trusted either: the caller has local files it would otherwise drop.
  def missing_blob_cids
    status = get_account_status
    expected = Integer(status['expectedBlobs'], exception: false)
    imported = Integer(status['importedBlobs'], exception: false)
    unless expected && imported && expected.positive?
      logger.warn("New PDS reports expectedBlobs=#{status['expectedBlobs'].inspect}, " \
                  "importedBlobs=#{status['importedBlobs'].inspect}; sending every file")
      return nil
    end

    missing = collect_all_missing_blobs.to_set
    if missing.size < expected - imported
      logger.warn("New PDS lists #{missing.size} missing files but expects #{expected} and has #{imported}; " \
                  "sending every file")
      return nil
    end

    logger.info("New PDS still needs #{missing.size} of #{expected} files")
    missing
  rescue StandardError => e
    logger.warn("Could not ask the new PDS which files it is missing (#{e.message}); sending every file")
    nil
  end

  # Collect all missing blob CIDs from the new PDS using pagination.
  # Returns an array of CID strings.
  def collect_all_missing_blobs
    all_missing = []
    cursor = nil

    loop do
      # 1000 is the lexicon's maximum page size.
      response = check_missing_blobs(cursor: cursor, limit: 1000)
      blobs = response['blobs'] || []
      all_missing.concat(blobs.map { |b| b['cid'] || b.to_s })

      cursor = response['cursor']
      break if cursor.nil? || cursor.empty? || blobs.empty?
    end

    all_missing
  end

  # Cleanup Methods

  def cleanup
    # Remove all migration work files
    self.class.cleanup_migration_files(migration.did)
  end

  def self.cleanup_migration_files(did)
    work_dir = Rails.root.join('tmp', 'goat', did)

    if Dir.exist?(work_dir)
      FileUtils.rm_rf(work_dir)
      Rails.logger.info("Cleaned up migration files for DID: #{did}")
    end
  rescue StandardError => e
    Rails.logger.error("Failed to cleanup migration files for #{did}: #{e.message}")
  end

  private

  MAX_RATE_LIMIT_RETRIES = 4
  MAX_RATE_LIMIT_WAIT = 60 # seconds
  # The longest wait with_rate_limit_retry's retries add up to; a limit
  # resetting later than this is a QuotaExhaustedError (rate_limit_error).
  QUOTA_WAIT_THRESHOLD = MAX_RATE_LIMIT_RETRIES * MAX_RATE_LIMIT_WAIT

  # --- Space request helpers -------------------------------------------------

  def space_client(side)
    side == :old ? old_pds_client : new_pds_client
  end

  def space_host(side)
    side == :old ? migration.old_pds_host : migration.new_pds_host
  end

  # The account's access token for that side, refreshed when it is about to
  # expire. Taken under the token lock like every other call
  # (fresh_access_token): the threads of a transfer share the client and its
  # single-use refresh token.
  def space_access_token(side)
    fresh_access_token(space_client(side))
  end

  # One attempt with the current access token, and one more with a fresh one
  # when the PDS turns it down (an access token lives about two hours, and a
  # space with many files can take longer than that). refresh_rejected_token
  # refreshes only if no other thread has done so since this one's token.
  def with_space_auth(side)
    token = space_access_token(side)
    yield token
  rescue SpaceRequestError => e
    raise unless space_token_rejected?(e)

    yield refresh_rejected_token(space_client(side), token)
  end

  # 401, or 400 ExpiredToken, which is how the reference PDS answers an
  # expired token (see token_rejected?), or 400 InvalidToken, its answer to
  # a malformed token or one with the wrong scope
  def space_token_rejected?(error)
    error.http_status == 401 ||
      (error.http_status == 400 && %w[ExpiredToken InvalidToken].include?(error.xrpc_error))
  end

  # The first listSpaces page, or why there is none. See list_spaces.
  def first_spaces_page(side, params)
    space_get_json(side, LIST_SPACES_NSID, params)
  rescue SpacesUnsupportedError, SpaceRequestError => e
    raise unless spaces_answer_to_check?(e)

    answer = [e.http_status, e.xrpc_error]
    if spaces_unsupported?(side, answer)
      record_spaces_check(side, "unsupported: #{answer.compact.join(' ')}")
      raise SpacesUnsupportedError.new("#{e.message} (answered like a method #{space_host(side)} doesn't have)",
                                       xrpc_error: e.xrpc_error, http_status: e.http_status)
    end

    record_spaces_check(side, "failed: #{answer.compact.join(' ')}")
    raise SpacesCheckFailedError.new(
      "Spaces check failed: #{space_host(side)} answered listSpaces with #{answer.compact.join(' ')}, " \
      "so it isn't known whether the account has spaces",
      http_status: e.http_status
    )
  end

  # The answers that can mean "no such method": 501, and client errors other
  # than a refused token (with_space_auth already renewed it once; it says
  # nothing about spaces). Other server errors are transient: retried.
  def spaces_answer_to_check?(error)
    status = error.http_status.to_i
    return true if status == 501
    return false unless (400..499).cover?(status)

    !(error.is_a?(SpaceRequestError) && space_token_rejected?(error))
  end

  # True when the PDS answers listSpaces exactly as it answers a method that
  # doesn't exist (same status, same XRPC error name), and the same session
  # works there, so the answer isn't about the session either.
  def spaces_unsupported?(side, answer)
    token = space_access_token(side)
    probe = space_probe(side, SPACE_PROBE_NSID, token)
    return false unless probe == answer

    space_probe(side, 'com.atproto.server.getSession', token).first == 200
  rescue StandardError => e
    logger.warn("Could not tell whether #{space_host(side)} has spaces: #{e.class}: #{e.message}")
    false
  end

  # [HTTP status, XRPC error name or nil] of a GET with the given token
  def space_probe(side, nsid, token)
    response = HTTParty.get(
      space_url(side, nsid).to_s,
      headers: { 'Authorization' => "Bearer #{token}", 'Accept' => 'application/json' },
      timeout: 30
    )
    parsed = JSON.parse(response.body.to_s) rescue {}
    [response.code, (parsed['error'].presence if parsed.is_a?(Hash))]
  end

  def record_spaces_check(side, outcome)
    migration.merge_progress!("spaces_check_#{side}" => outcome)
  rescue StandardError => e
    logger.warn("Could not record the spaces check for #{migration.token}: #{e.message}")
  end

  def space_url(side, nsid, params = nil)
    uri = URI("#{space_host(side)}/xrpc/#{nsid}")
    uri.query = URI.encode_www_form(params) if params.present?
    uri
  end

  def space_get_json(side, nsid, params)
    with_rate_limit_retry(nsid) do
      with_space_auth(side) do |token|
        response = HTTParty.get(
          space_url(side, nsid, params).to_s,
          headers: { 'Authorization' => "Bearer #{token}", 'Accept' => 'application/json' },
          timeout: 60
        )
        raise_space_error(nsid, response.code, response.body) unless response.success?

        JSON.parse(response.body)
      end
    end
  rescue JSON::ParserError => e
    raise SpaceRequestError, "#{nsid}: unreadable answer: #{e.message}"
  rescue GoatError
    raise
  rescue *TIMEOUT_ERRORS => e
    raise TimeoutError, "#{nsid}: #{e.class}: #{e.message}"
  rescue StandardError => e
    raise SpaceRequestError, "#{nsid}: #{e.message}"
  end

  # Streams a binary answer (a STAR archive or a file) to disk
  def space_download(side, nsid, params, path)
    path = Pathname.new(path)
    # Written aside and renamed when complete: a file at path is always whole,
    # and a failed download leaves a copy an earlier one kept (INF-140).
    part = Pathname.new("#{path}.part")
    FileUtils.mkdir_p(path.dirname)

    with_rate_limit_retry(nsid) do
      with_space_auth(side) do |token|
        uri = space_url(side, nsid, params)
        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = (uri.scheme == 'https')
        http.open_timeout = 30
        http.read_timeout = 600

        request = Net::HTTP::Get.new(uri)
        request['Authorization'] = "Bearer #{token}"

        http.request(request) do |response|
          raise_space_error(nsid, response.code.to_i, response.read_body) unless response.is_a?(Net::HTTPSuccess)

          File.open(part, 'wb') { |file| response.read_body { |chunk| file.write(chunk) } }
          File.rename(part, path)
        end
      end
    end

    path.to_s
  rescue GoatError
    FileUtils.rm_f(part)
    raise
  rescue *TIMEOUT_ERRORS => e
    FileUtils.rm_f(part)
    raise TimeoutError, "#{nsid}: #{e.class}: #{e.message}"
  rescue StandardError => e
    FileUtils.rm_f(part)
    raise SpaceRequestError, "#{nsid}: #{e.message}"
  end

  # Posts a STAR archive from disk
  def space_upload(side, nsid, path)
    raise GoatError, "#{nsid}: archive not found: #{path}" unless File.exist?(path)

    with_rate_limit_retry(nsid) do
      with_space_auth(side) do |token|
        uri = space_url(side, nsid)
        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = (uri.scheme == 'https')
        http.open_timeout = 30
        http.read_timeout = 600

        request = Net::HTTP::Post.new(uri)
        request['Authorization'] = "Bearer #{token}"
        request['Content-Type'] = SPACE_ARCHIVE_TYPE
        request['Content-Length'] = File.size(path).to_s

        response = File.open(path, 'rb') do |file|
          request.body_stream = file
          http.request(request)
        end
        raise_space_error(nsid, response.code.to_i, response.body) unless response.is_a?(Net::HTTPSuccess)
      end
    end
    true
  rescue GoatError
    raise
  rescue *TIMEOUT_ERRORS => e
    raise TimeoutError, "#{nsid}: #{e.class}: #{e.message}"
  rescue StandardError => e
    raise SpaceRequestError, "#{nsid}: #{e.message}"
  end

  # Sorts a failed spaces call into: no spaces on that PDS, data the new PDS
  # refuses for good, rate limited, or worth retrying
  def raise_space_error(nsid, status, body)
    parsed = JSON.parse(body.to_s) rescue {}
    parsed = {} unless parsed.is_a?(Hash)
    name = parsed['error'].presence
    detail = parsed['message'].presence || name || "HTTP #{status}"
    message = "#{nsid}: #{status} #{detail}"

    # "No such method". For listSpaces, first_spaces_page checks this
    # against a method that doesn't exist before it counts as "no spaces".
    if status == 501 || SPACE_UNKNOWN_METHOD_ERRORS.include?(name) || (status == 404 && name.nil?)
      raise SpacesUnsupportedError.new(message, xrpc_error: name, http_status: status)
    end
    if status == 429
      raise RateLimitError.new(message, http_status: status)
    end
    if SPACE_IMPORT_REJECTIONS.include?(name) && nsid.start_with?('com.atproto.space.import')
      raise SpaceImportRejectedError.new(message, http_status: status, body_snippet: name)
    end

    raise SpaceRequestError.new(message, xrpc_error: name, http_status: status,
                                         body_snippet: body.to_s.gsub(/\s+/, ' ').strip[0, 200].presence)
  end

  # Where a space's archives are kept while they move. A space reference is
  # an at:// URI, so it is hashed into a directory name.
  def space_work_path(space, file)
    work_dir.join('spaces', Digest::SHA256.hexdigest(space)[0, 16], file)
  end

  # Retry a block with exponential backoff when rate-limited (HTTP 429).
  # Waits until the reset time the PDS names (Retry-After or RateLimit-Reset)
  # when there is one; otherwise 2^attempt seconds. Both get random jitter.
  # Retries up to MAX_RATE_LIMIT_RETRIES times before re-raising. Short sleeps
  # (up to 60s) are safe in Sidekiq workers; a QuotaExhaustedError, whose
  # reset is further away than all of them together, is re-raised at once
  # (see rate_limit_error).
  def with_rate_limit_retry(label = 'operation')
    attempt = 0
    begin
      yield
    rescue QuotaExhaustedError => e
      logger.warn("Rate limited on #{label} until #{e.reset_at&.utc&.iso8601} " \
                  "(limit #{e.limit.inspect}); not retrying before then")
      raise
    rescue RateLimitError => e
      attempt += 1
      if attempt > MAX_RATE_LIMIT_RETRIES
        logger.error("Rate limit retries exhausted for #{label} after #{MAX_RATE_LIMIT_RETRIES} attempts")
        raise
      end

      wait = [e.wait_seconds || 2**attempt, MAX_RATE_LIMIT_WAIT].min

      # Add jitter (0-25% of wait time) to avoid thundering herd
      jitter = rand * wait * 0.25
      total_wait = wait + jitter

      logger.warn("Rate limited on #{label} (attempt #{attempt}/#{MAX_RATE_LIMIT_RETRIES}), retrying in #{total_wait.round(1)}s")
      sleep(total_wait)
      retry
    end
  end

  # The error for a 429, built from what the PDS says about the limit.
  # `headers` answers [] case-insensitively (a Net::HTTPResponse, or
  # HTTParty's headers).
  #
  # The reference PDS sends RateLimit-Limit, -Remaining, -Reset (a Unix time)
  # and -Policy with every 429, and Retry-After only since 2026-07; bsky.social
  # sends no Retry-After. A window ending later than with_rate_limit_retry's
  # waits reach (QUOTA_WAIT_THRESHOLD) makes a QuotaExhaustedError: retrying
  # sooner only collects more refusals. Shorter windows are waited out in
  # MAX_RATE_LIMIT_WAIT steps, as before.
  def rate_limit_error(message, headers, **context)
    now = Time.current
    reset_at = retry_after_time(headers['Retry-After'], now) ||
               rate_limit_reset_time(headers['RateLimit-Reset'], now)
    reset_at = nil if reset_at && reset_at <= now
    retry_after = reset_at && (reset_at - now).ceil
    details = {
      retry_after: retry_after,
      reset_at: reset_at,
      limit: Integer(headers['RateLimit-Limit'].to_s, exception: false),
      remaining: Integer(headers['RateLimit-Remaining'].to_s, exception: false),
      **context
    }

    if retry_after && retry_after > QUOTA_WAIT_THRESHOLD
      QuotaExhaustedError.new("#{message}; refused until #{reset_at.utc.iso8601}", **details)
    else
      RateLimitError.new(message, **details)
    end
  end

  # Retry-After is either seconds or an HTTP date (RFC 9110).
  def retry_after_time(value, now)
    value = value.to_s.strip
    return nil if value.empty?
    return now + value.to_i if value.match?(/\A\d+\z/)

    Time.httpdate(value).in_time_zone
  rescue ArgumentError
    nil
  end

  # RateLimit-Reset is a Unix time on the reference PDS; the IETF RateLimit
  # header draft uses seconds left instead. A value below 10^9 can only be the
  # latter.
  def rate_limit_reset_time(value, now)
    seconds = Integer(value.to_s.strip, exception: false)
    return nil unless seconds

    seconds >= 1_000_000_000 ? Time.zone.at(seconds) : now + seconds
  end

  # Execute shell command with timeout (used for curl in export_repo)
  def execute_command(*cmd, env: {}, timeout: DEFAULT_TIMEOUT)
    stdout = ''
    stderr = ''
    status = nil

    # Execute command with explicit working directory (thread-safe alternative to chdir)
    begin
      Timeout.timeout(timeout) do
        stdout, stderr, status = Open3.capture3(env, *cmd, chdir: work_dir)
      end
    rescue Timeout::Error
      raise TimeoutError, "Command timed out after #{timeout} seconds: #{cmd.join(' ')}"
    end

    [stdout, stderr, status]
  end

  # Create a TokenPdsClient for old PDS using stored tokens.
  # Minisky's check_access handles token validation and refresh automatically:
  # - If the access token is still valid (>60s remaining), it's reused as-is
  # - If expired or missing, minisky calls refreshSession and persists via save_config
  def create_token_authenticated_client(host:, identifier:)
    logger.info("Creating token-authenticated PDS client for #{host} (#{identifier})")

    refresh_token = migration.old_refresh_token
    raise AuthenticationError, "No old PDS refresh token available" if refresh_token.blank?

    client = TokenPdsClient.new(
      host,
      identifier,
      access_token: migration.old_access_token,
      refresh_token: refresh_token,
      on_token_refresh: ->(access, refresh) {
        migration.update_old_pds_tokens!(access_token: access, refresh_token: refresh)
      }
    )

    # Eagerly validate tokens so callers that extract config['access_token']
    # for direct HTTP calls (e.g. export_repo curl) get a valid token.
    client.check_access

    logger.info("Token-authenticated PDS client created for #{host}")
    client
  rescue StandardError => e
    raise AuthenticationError, "Failed to create token-authenticated client for #{host}: #{e.message}"
  end

  # Get new PDS service DID
  def get_new_pds_service_did
    url = "#{migration.new_pds_host}/xrpc/com.atproto.server.describeServer"

    response = HTTParty.get(url, timeout: 30)

    unless response.success?
      raise NetworkError, "Failed to describe server: #{response.code} #{response.message}"
    end

    parsed = JSON.parse(response.body)
    parsed['did']
  rescue StandardError => e
    raise NetworkError, "Failed to get PDS service DID: #{e.message}"
  end

  # Headers for reads from the old PDS's sync endpoints (getBlob/listBlobs).
  # Once the old account is deactivated (which is the case when a user retries
  # missing blobs after the migration completes), the PDS only serves the repo's
  # sync data to the authenticated owner or an admin — an anonymous request gets
  # RepoDeactivated. We therefore attach the owner's Bearer token when a valid
  # old-PDS session is available. Best-effort: if no session can be established
  # (e.g. credentials already cleared), the base headers are returned unchanged
  # and the caller surfaces the PDS's error. The old-PDS refresh token keeps
  # working on a deactivated account, so this needs no password.
  def old_pds_read_headers(base = {})
    return base unless migration.has_old_pds_tokens?
    token = fresh_access_token(old_pds_client)
    token.present? ? base.merge('Authorization' => "Bearer #{token}") : base
  rescue StandardError => e
    logger.warn("Could not obtain old PDS owner token for authenticated read: #{e.message}")
    base
  end

  # Access tokens live about two hours, and moving a large account's files
  # takes longer. Every direct HTTP call takes its token from here, so minisky
  # refreshes it when less than a minute is left instead of the call sending a
  # dead one.
  def fresh_access_token(client)
    @token_lock.synchronize do
      client.check_access
      client.config['access_token']
    end
  end

  # The PDS turned down a token that looked valid, for example because it was
  # revoked or the clocks disagree. Refresh it, unless another thread already
  # did while this one waited, and return the token to retry with.
  def refresh_rejected_token(client, rejected_token)
    @token_lock.synchronize do
      client.perform_token_refresh if client.config['access_token'] == rejected_token
      client.config['access_token']
    end
  end

  # The reference PDS answers an expired access token with 400 ExpiredToken,
  # not 401.
  def token_rejected?(response)
    status = response.code.to_i
    return true if status == 401
    return false unless status == 400

    JSON.parse(response.body.to_s)['error'] == 'ExpiredToken'
  rescue JSON::ParserError
    false
  end

  # PDS client management using minisky
  # Returns a cached TokenPdsClient for the old (source) PDS
  # Uses stored refresh token to obtain fresh access tokens
  # POST to an XRPC procedure that takes no input, without a request body,
  # retrying the transient "A request body was provided when none was expected"
  # 400 that proxies such as Cloudflare Tunnel provoke by re-framing bodyless
  # requests as chunked. One unlucky framing must not fail a whole migration.
  def post_no_input(client, method, attempts: NO_INPUT_ATTEMPTS)
    attempt = 0
    begin
      attempt += 1
      client.post_request_without_body(method)
    rescue Minisky::ClientErrorResponse => e
      if e.status == 400 && e.message.match?(NO_INPUT_BODY_ERROR) && attempt < attempts
        wait = 2**attempt
        logger.warn("#{method} rejected with a body-framing error (attempt #{attempt}/#{attempts}); retrying in #{wait}s")
        sleep(wait)
        retry
      end
      raise
    end
  end

  def old_pds_client
    @pds_clients ||= {}
    @pds_clients[:old_pds] ||= create_token_authenticated_client(
      host: migration.old_pds_host,
      identifier: migration.old_handle
    )
  end

  # Returns a cached client for the new (target) PDS.
  # Prefers reusing stored tokens (from migration_in or a previous job's password login).
  # Falls back to password-based login only when no tokens are available.
  def new_pds_client
    @pds_clients ||= {}
    @pds_clients[:new_pds] ||= if migration.has_new_pds_tokens?
      create_new_pds_token_client
    else
      create_new_pds_password_client
    end
  end

  # Creates a token-authenticated client for the new (target) PDS.
  # Used for migration_in where we have pre-authenticated tokens from the wizard,
  # or for migration_out after the first job persisted tokens.
  def create_new_pds_token_client
    logger.info("Creating token-authenticated client for new PDS: #{migration.new_pds_host}")

    refresh_token = migration.new_refresh_token
    raise AuthenticationError, "No new PDS refresh token available" if refresh_token.blank?

    client = TokenPdsClient.new(
      migration.new_pds_host,
      migration.did,
      access_token: migration.new_access_token,
      refresh_token: refresh_token,
      on_token_refresh: ->(access, refresh) {
        migration.update_new_pds_tokens!(access_token: access, refresh_token: refresh)
      }
    )

    client.check_access

    logger.info("Token-authenticated client created for new PDS")
    client
  rescue Minisky::ClientErrorResponse => e
    # The stored refresh token was rejected by the PDS (e.g. "Token has been
    # revoked" / ExpiredToken). ATProto refresh tokens are single-use and can be
    # burned by job retries or sweeper re-enqueue races, leaving the migration
    # holding a stale token. When we still have the account password (always the
    # case for migration_out), recover by performing a fresh createSession login
    # instead of failing the whole migration. This persists new tokens that
    # subsequent jobs reuse.
    if migration.password.present?
      logger.warn("New PDS token rejected (#{e.message}); falling back to password login")
      create_new_pds_password_client
    else
      raise AuthenticationError, "Failed to create token-authenticated client for new PDS: #{e.message}"
    end
  rescue StandardError => e
    raise AuthenticationError, "Failed to create token-authenticated client for new PDS: #{e.message}"
  end

  # Creates a client for the new PDS using password-based login (migration_out).
  # After the first login, persists tokens so subsequent jobs can reuse them
  # without re-authenticating with the password.
  def create_new_pds_password_client
    host = migration.new_pds_host
    identifier = migration.did
    logger.info("Creating password-based PDS client for #{host} (#{identifier})")

    client = PdsClient.new(host, identifier, migration.password)

    # Perform login to get tokens
    client.log_in

    # Persist tokens so the next job can reuse them via create_new_pds_token_client
    access_token = client.config['access_token']
    refresh_token = client.config['refresh_token']
    if access_token.present? && refresh_token.present?
      migration.update_new_pds_tokens!(access_token: access_token, refresh_token: refresh_token)
      logger.info("Persisted new PDS tokens for reuse by subsequent jobs")
    end

    logger.info("PDS client authenticated for #{host}")
    client
  rescue RateLimitError
    raise  # Re-raise rate limit errors for proper retry handling
  rescue StandardError => e
    raise AuthenticationError, "Failed to create PDS client for #{host}: #{e.message}"
  end

  # Clear cached PDS clients (e.g., after logout)
  def clear_pds_clients
    @pds_clients = {}
  end

  # Class methods for handle resolution

  # Sanitize a handle by stripping whitespace, removing @ prefix,
  # removing Unicode bidi control characters, and downcasing.
  # This prevents homograph/spoofing attacks using invisible characters.
  BIDI_CONTROL_CHARS = /[\u200E\u200F\u202A-\u202E\u2066-\u2069]/.freeze

  def self.clean_handle(handle)
    return nil if handle.nil?

    handle
      .strip
      .sub(/\A@/, '')
      .gsub(BIDI_CONTROL_CHARS, '')
      .downcase
  end

  # Resolve a handle to a DID.
  #
  # Strategies are tried in the order the AT Protocol identity spec prefers:
  #   1. DNS TXT record at _atproto.<handle>
  #   2. HTTPS well-known endpoint at https://<handle>/.well-known/atproto-did
  #   3. A PDS inferred from the handle itself (user.pds.example.com)
  #   4. Well-known public PDS instances
  #
  # Raises HandleNotFoundError when the network answered and no strategy found a
  # DID, and NetworkError when we could not reach the network to ask. Callers
  # depend on that distinction to decide whether the user or the service is at
  # fault, so keep the two apart.
  def self.resolve_handle_to_did(handle, deadline: nil)
    handle = clean_handle(handle)
    deadline ||= resolution_deadline
    Rails.logger.info("Resolving handle to DID: #{handle}")

    failures = []

    did = resolve_did_via_dns(handle, deadline, failures)
    return did if did.present?

    did = resolve_did_via_well_known(handle, deadline, failures)
    return did if did.present?

    did = resolve_did_via_inferred_pds(handle, deadline, failures)
    return did if did.present?

    did = resolve_did_via_public_pds(handle, deadline, failures)
    return did if did.present?

    raise NetworkError, "Handle resolution unavailable for #{handle}: #{failures.join('; ')}" if failures.any?

    raise HandleNotFoundError, "Could not resolve handle #{handle} to DID"
  end

  # Strategy 1 - DNS TXT record at _atproto.<handle>.
  def self.resolve_did_via_dns(handle, deadline, failures)
    timeout = attempt_timeout(deadline)
    return nil if timeout.zero?

    txt_record = "_atproto.#{handle}"
    Rails.logger.debug("Attempting DNS TXT lookup for #{txt_record}")

    resolver = Resolv::DNS.new
    # Resolv's default retry ladder (5s, 10s, 20s, 40s) can outlive the entire
    # budget against a resolver that is present but answering nothing - which is
    # exactly what a stale container resolv.conf looks like.
    resolver.timeouts = [timeout]

    begin
      resolver.getresources(txt_record, Resolv::DNS::Resource::IN::TXT).each do |record|
        record.strings.each do |string|
          next unless string.start_with?('did=')

          did = string.sub('did=', '')
          Rails.logger.info("Resolved handle #{handle} to DID via DNS: #{did}")
          return did
        end
      end
      nil
    ensure
      resolver.close
    end
  rescue StandardError => e
    record_resolution_failure(e, failures, "DNS TXT lookup for #{handle}")
    nil
  end

  # Strategy 2 - HTTPS well-known endpoint.
  #
  # This method's contract has always documented this strategy, but until now it
  # was never implemented: a handle on a PDS other than bsky.social with no DNS
  # TXT record could only resolve if bsky.social happened to answer for it.
  def self.resolve_did_via_well_known(handle, deadline, failures)
    timeout = attempt_timeout(deadline)
    return nil if timeout.zero?

    url = "https://#{handle}/.well-known/atproto-did"
    Rails.logger.debug("Attempting HTTP well-known lookup at #{url}")

    response = HTTParty.get(url, timeout: timeout, follow_redirects: true)
    return nil unless response.success?

    # Remote-controlled body: accept only something that actually looks like a DID.
    did = response.body.to_s.strip
    return nil unless did.start_with?('did:') && did.length <= MAX_DID_LENGTH

    Rails.logger.info("Resolved handle #{handle} to DID via well-known: #{did}")
    did
  rescue StandardError => e
    record_resolution_failure(e, failures, "well-known lookup for #{handle}")
    nil
  end

  # Strategy 3 - a PDS inferred from the handle (e.g. euro11.pds.example.com).
  def self.resolve_did_via_inferred_pds(handle, deadline, failures)
    return nil unless handle.include?('.pds.')

    parts = handle.split('.')
    return nil if parts.length < 3

    resolve_did_via_pds_host(handle, "https://#{parts[1..-1].join('.')}", deadline, failures)
  end

  # Strategy 4 - configured, then well-known public, PDS instances.
  def self.resolve_did_via_public_pds(handle, deadline, failures)
    handle_resolution_pds_hosts.each do |pds_host|
      did = resolve_did_via_pds_host(handle, pds_host, deadline, failures)
      return did if did.present?
    end
    nil
  end

  # com.atproto.identity.resolveHandle against a single PDS.
  def self.resolve_did_via_pds_host(handle, pds_host, deadline, failures)
    timeout = attempt_timeout(deadline)
    return nil if timeout.zero?

    url = "#{pds_host}/xrpc/com.atproto.identity.resolveHandle"
    response = HTTParty.get(url, query: { handle: handle }, timeout: timeout)
    # A non-success response is a real answer: this PDS does not know the handle.
    # Only a raised exception counts as "we could not ask".
    return nil unless response.success?

    did = JSON.parse(response.body)['did']
    return nil if did.blank?

    Rails.logger.info("Resolved handle #{handle} to DID via #{pds_host}: #{did}")
    did
  rescue StandardError => e
    record_resolution_failure(e, failures, "resolveHandle via #{pds_host}")
    nil
  end

  # Monotonic, so a wall-clock adjustment cannot stretch or collapse the budget
  # part-way through a resolution.
  def self.resolution_deadline(budget = HANDLE_RESOLUTION_BUDGET)
    Process.clock_gettime(Process::CLOCK_MONOTONIC) + budget
  end

  # Seconds a single attempt may take: whatever is left of the budget, capped.
  # Zero means the budget is spent and the caller should stop.
  def self.attempt_timeout(deadline)
    remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
    return 0 if remaining < MIN_ATTEMPT_TIMEOUT

    [remaining, HANDLE_RESOLUTION_ATTEMPT_TIMEOUT].min
  end

  # Record a failed strategy, distinguishing "could not reach the network" from
  # "the network answered, this just isn't it".
  def self.record_resolution_failure(error, failures, context)
    if network_error?(error)
      Rails.logger.warn("#{context} failed (network): #{error.class}: #{error.message}")
      failures << "#{context} (#{error.class})"
    else
      Rails.logger.debug("#{context} failed: #{error.class}: #{error.message}")
    end
  end

  def self.network_error?(error)
    NETWORK_ERRORS.any? { |klass| error.is_a?(klass) }
  end

  # The current DID document data in PLC ({ 'verificationMethods' => ...,
  # 'rotationKeys' => ..., 'alsoKnownAs' => ..., 'services' => ... })
  def self.plc_document_data(did)
    plc_host = ENV.fetch('ATP_PLC_HOST', 'https://plc.directory')
    response = HTTParty.get("#{plc_host}/#{did}/data", timeout: 15)
    raise NetworkError, "PLC answered #{response.code} for #{did}/data" unless response.success?

    JSON.parse(response.body)
  end

  # Get the PDS host for a given DID by querying the PLC directory
  def self.resolve_did_to_pds(did, deadline: nil)
    Rails.logger.info("Resolving DID to PDS: #{did}")

    plc_host = ENV.fetch('ATP_PLC_HOST', 'https://plc.directory')
    url = "#{plc_host}/#{did}"

    timeout = deadline ? attempt_timeout(deadline) : HANDLE_RESOLUTION_ATTEMPT_TIMEOUT
    raise NetworkError, "Ran out of time resolving #{did} to a PDS" if timeout.zero?

    response = HTTParty.get(url, timeout: timeout)

    # PLC answered that it has never heard of this DID - that is a real answer,
    # not a failure to reach the network.
    raise HandleNotFoundError, "DID #{did} is not registered in PLC" if response.code == 404

    unless response.success?
      raise NetworkError, "Failed to fetch DID document from PLC: #{response.code} #{response.message}"
    end

    parsed = JSON.parse(response.body)

    # Extract PDS endpoint from service array
    service = parsed['service']&.find { |s| s['id'] == '#atproto_pds' }

    unless service && service['serviceEndpoint']
      raise GoatError, "No PDS endpoint found in DID document for #{did}"
    end

    pds_host = service['serviceEndpoint']
    Rails.logger.info("Resolved DID #{did} to PDS: #{pds_host}")

    pds_host
  rescue GoatError
    # Already classified above - re-raising as NetworkError would hide a
    # HandleNotFoundError behind a "network is down" message.
    raise
  rescue JSON::ParserError => e
    raise GoatError, "Invalid JSON in PLC response: #{e.message}"
  rescue StandardError => e
    raise NetworkError, "Failed to resolve DID to PDS: #{e.message}"
  end

  # Detect if a handle is DNS-verified (custom domain) or PDS-hosted
  # Returns a hash with { type: 'dns_verified' | 'pds_hosted', verified_via: 'dns' | 'http_wellknown' | 'pds_api' }
  #
  # A handle is PDS-hosted if it sits on a domain its PDS hands out: a known
  # suffix, the PDS hostname (user.pds.example.com on pds.example.com) or one of
  # the PDS's availableUserDomains (user.mu.social on eurosky.social).
  # A handle is DNS-verified (custom domain) only if the user owns the domain
  # independently of any PDS.
  def self.detect_handle_type(handle)
    handle = clean_handle(handle)
    Rails.logger.info("Detecting handle type for: #{handle}")

    # Normalize handle
    domain = handle

    # If handle ends with known PDS-hosted suffix, it's definitely PDS-hosted
    # (EuroskyConfig.pds_hosted_handle_suffixes, PDS_HOSTED_HANDLE_SUFFIXES)
    if EuroskyConfig.pds_hosted_handle_suffixes.any? { |suffix| domain.end_with?(suffix) }
      Rails.logger.info("Handle #{handle} identified as PDS-hosted (known suffix)")
      return {
        type: 'pds_hosted',
        verified_via: 'pds_api',
        can_preserve: false,
        reason: 'This handle is hosted by the PDS provider and cannot be transferred'
      }
    end

    # Check if the handle's domain suffix matches the source PDS hostname.
    # For handles like "user.pds.example.com", the PDS is "pds.example.com".
    # These are PDS-hosted handles even though they have DNS records (set by the PDS).
    if handle_matches_source_pds?(domain)
      Rails.logger.info("Handle #{handle} identified as PDS-hosted (domain suffix matches source PDS)")
      return {
        type: 'pds_hosted',
        verified_via: 'pds_api',
        can_preserve: false,
        reason: 'This handle is hosted by the PDS provider and cannot be transferred'
      }
    end

    # Try DNS TXT record lookup
    begin
      txt_record = "_atproto.#{domain}"
      Rails.logger.debug("Attempting DNS TXT lookup for #{txt_record}")

      require 'resolv'
      resolver = Resolv::DNS.new
      txt_records = resolver.getresources(txt_record, Resolv::DNS::Resource::IN::TXT)

      txt_records.each do |record|
        record.strings.each do |string|
          if string.start_with?('did=')
            Rails.logger.info("Handle #{handle} identified as DNS-verified (DNS TXT record found)")
            return {
              type: 'dns_verified',
              verified_via: 'dns',
              can_preserve: true,
              dns_record: string
            }
          end
        end
      end
    rescue StandardError => e
      Rails.logger.debug("DNS lookup failed for #{handle}: #{e.message}")
      # Continue to check HTTP well-known
    end

    # Try HTTP well-known endpoint
    begin
      url = "https://#{domain}/.well-known/atproto-did"
      Rails.logger.debug("Attempting HTTP well-known lookup at #{url}")

      response = HTTParty.get(url, timeout: 5, follow_redirects: true)

      if response.success? && response.body&.start_with?('did:')
        Rails.logger.info("Handle #{handle} identified as custom domain (HTTP well-known)")
        return {
          type: 'dns_verified',
          verified_via: 'http_wellknown',
          can_preserve: true
        }
      end
    rescue StandardError => e
      Rails.logger.debug("HTTP well-known lookup failed for #{handle}: #{e.message}")
      # Continue
    end

    # If no DNS or HTTP well-known found, it's likely PDS-hosted
    Rails.logger.info("Handle #{handle} identified as PDS-hosted (no DNS/well-known found)")
    {
      type: 'pds_hosted',
      verified_via: 'pds_api',
      can_preserve: false,
      reason: 'This handle is hosted by the PDS provider and cannot be transferred'
    }
  rescue StandardError => e
    Rails.logger.warn("Error detecting handle type for #{handle}: #{e.message}")
    # Default to PDS-hosted on error
    {
      type: 'pds_hosted',
      verified_via: 'unknown',
      can_preserve: false,
      reason: 'Could not verify handle type'
    }
  end

  # Check if a handle sits on a domain its source PDS hands out, either the PDS
  # hostname itself ("user.pds.example.com" on pds.example.com) or one of the
  # PDS's availableUserDomains ("user.mu.social" on eurosky.social,
  # "user.oso.social" on pds.oso.social). The PDS answers DNS/well-known lookups
  # for these handles, so without this check they pass for custom domains.
  #
  # when_unknown is the answer when the handle's PDS or that PDS's domain list
  # can't be found out. It defaults to true for the wizard: keeping a handle
  # the old PDS owns breaks it once the old account is deactivated, while a
  # custom-domain user who isn't offered to keep theirs can set it again after
  # the move.
  def self.handle_matches_source_pds?(handle, when_unknown: true)
    parts = handle.split('.')
    return false if parts.length < 3

    did = resolve_handle_to_did(handle)
    pds_host = resolve_did_to_pds(did)
    pds_hostname = URI.parse(pds_host).host&.downcase
    return when_unknown unless pds_hostname

    # Check if the handle's domain suffix matches the PDS hostname
    # e.g., "euro11-06.pds.local.theeverythingapp.de" ends with "pds.local.theeverythingapp.de"
    return true if handle.end_with?(".#{pds_hostname}")

    domains = pds_handle_domains(pds_host)
    if domains.nil?
      Rails.logger.warn("No handle domains from #{pds_host}; treating #{handle} as #{when_unknown ? '' : 'not '}PDS-owned")
      return when_unknown
    end

    domains.any? { |domain| handle.end_with?(domain) }
  rescue StandardError => e
    Rails.logger.warn("Could not find the PDS of #{handle} (#{e.class}: #{e.message}); treating it as #{when_unknown ? '' : 'not '}PDS-owned")
    when_unknown
  end

  # The PDS's describeServer answer, or nil when it can't be had.
  def self.describe_server(pds_host)
    url = "#{pds_host.chomp('/')}/xrpc/com.atproto.server.describeServer"
    response = HTTParty.get(url, timeout: 5)
    unless response.success?
      Rails.logger.warn("describeServer on #{pds_host} answered #{response.code}")
      return nil
    end

    info = JSON.parse(response.body)
    info.is_a?(Hash) ? info : nil
  rescue StandardError => e
    Rails.logger.warn("Could not ask #{pds_host} to describe itself: #{e.class}: #{e.message}")
    nil
  end

  # Handle domains a PDS hands out to its users, from its describeServer
  # availableUserDomains, normalized like PDS_HOSTED_HANDLE_SUFFIXES. Nil when
  # the PDS can't be asked or answers without the (required) list, so callers
  # can tell "unknown" from "none".
  def self.pds_handle_domains(pds_host)
    domains = describe_server(pds_host)&.dig('availableUserDomains')
    return nil unless domains.is_a?(Array)

    domains.filter_map { |domain| EuroskyConfig.normalize_handle_suffix(domain) if domain.is_a?(String) }
  end

  # Whether a handle is one name on one of these domains (alice + .mu.social).
  # The reference PDS refuses a dot in the name part of a handle on its own
  # domains, so alice.mu.social.eurosky.social is not a handle it will create.
  def self.single_name_on_domains?(handle, domains)
    name_on_domains(handle, domains).present?
  end

  # The name and the domain of a handle that is one name on one of these
  # domains (["alice", ".mu.social"]), nil for any other handle.
  def self.name_on_domains(handle, domains)
    domains.each do |domain|
      name = handle.delete_suffix(domain)
      return [name, domain] if name != handle && name.present? && !name.include?('.')
    end
    nil
  end

  # How long the name part of a handle on a PDS's own domains may be. No PDS
  # says so in describeServer: these are the limits the reference PDS has in
  # its code (ensureHandleServiceConstraints in @atproto/pds, "Handle too
  # short" and "Handle too long"), which the Eurosky PDS runs unchanged. A
  # handle on a custom domain has no such limit.
  HANDLE_NAME_MIN_LENGTH = 3
  HANDLE_NAME_MAX_LENGTH = 18

  # :too_short or :too_long when the handle is one name on one of these
  # domains and createAccount would refuse that name for its length, with the
  # domain it sits on. Nil for a name of an allowed length and for a handle
  # that is not on these domains.
  def self.handle_name_length_problem(handle, domains)
    name, domain = name_on_domains(handle, domains || [])
    return nil unless name

    return [:too_short, domain] if name.length < HANDLE_NAME_MIN_LENGTH
    return [:too_long, domain] if name.length > HANDLE_NAME_MAX_LENGTH

    nil
  end

  # Whether a handle sits on a domain its PDS hands out (the checks
  # detect_handle_type runs before DNS/well-known), answering when_unknown
  # when the PDS can't be asked.
  def self.pds_owned_handle?(handle, when_unknown: true)
    handle = clean_handle(handle)
    EuroskyConfig.pds_hosted_handle_suffixes.any? { |suffix| handle.end_with?(suffix) } ||
      handle_matches_source_pds?(handle, when_unknown: when_unknown)
  end

  # Whether two PDS addresses are the same server: the same host, or two
  # names for one server, told apart by describeServer (myatproto.social and
  # blacksky.app are both did:web:blacksky.app). Moving an account onto the
  # PDS it already lives on would end with ActivateAccountJob deactivating it.
  def self.same_pds?(host_a, host_b)
    return true if same_pds_by_address?(host_a, host_b)

    did_a = describe_server(normalize_pds_url(host_a))&.dig('did')
    did_a.present? && did_a == describe_server(normalize_pds_url(host_b))&.dig('did')
  end

  # Bluesky's accounts live on *.host.bsky.network PDSes behind the bsky.social
  # entryway, which answers for every one of them (describeRepo, login) under
  # its own describeServer did - so neither the host nor the did matches.
  BLUESKY_ENTRYWAY_HOST = 'bsky.social'.freeze
  BLUESKY_PDS_HOST_SUFFIX = '.host.bsky.network'.freeze

  # Whether two PDS addresses are known to be the same server without asking
  # either: the same host (scheme-less input, a trailing slash and case don't
  # matter), or both Bluesky-hosted.
  def self.same_pds_by_address?(host_a, host_b)
    key_a = pds_host_key(host_a)
    key_b = pds_host_key(host_b)
    return false if key_a.blank? || key_b.blank?

    key_a == key_b || (bluesky_hosted?(key_a) && bluesky_hosted?(key_b))
  end

  def self.bluesky_hosted?(host_key)
    name = host_key.split(':').first
    name == BLUESKY_ENTRYWAY_HOST || name.end_with?(BLUESKY_PDS_HOST_SUFFIX)
  end

  def self.normalize_pds_url(host)
    url = host.to_s.strip.chomp('/')
    url.match?(%r{\Ahttps?://}i) ? url : "https://#{url}"
  end

  def self.pds_host_key(host)
    return nil if host.blank?

    uri = URI.parse(normalize_pds_url(host))
    uri.host && "#{uri.host.downcase}:#{uri.port}"
  rescue URI::InvalidURIError
    nil
  end

  # Convenience method to resolve handle directly to PDS host
  # Returns a hash with { did: '...', pds_host: '...' }
  def self.resolve_handle(handle)
    # One budget for the whole handle -> DID -> PDS chain, not one per leg.
    deadline = resolution_deadline
    did = resolve_handle_to_did(handle, deadline: deadline)
    pds_host = resolve_did_to_pds(did, deadline: deadline)

    {
      did: did,
      pds_host: pds_host
    }
  end
end
