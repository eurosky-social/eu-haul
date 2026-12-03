# CreateAccountJob - First step of PDS migration
#
# This job creates a deactivated account on the new PDS with the user's existing DID.
# It's the first step in the migration pipeline after the migration record is created.
#
# Flow:
# 1. Find migration by ID
# 2. Create GoatService instance
#    While the spaces move is off (EuroskyConfig.move_spaces?), an account
#    with spaces is stopped here, before anything is created (EUR-636)
# 3. Log in to old PDS (to authenticate)
# 4. Get service auth token from old PDS for new PDS
# 5. Create deactivated account on new PDS with existing DID
# 6. Update migration status to pending_repo
# 7. Advance to ImportRepoJob
#
# Error Handling:
# - Retries up to 3 times on failure
# - Marks migration as failed if all retries exhausted
# - Handles GoatService exceptions (AuthenticationError, NetworkError, GoatError)
# - Logs all operations for debugging
#
# Queue: critical (processed by dedicated Sidekiq process, never blocked by blob jobs)
# Retry: 3 attempts with exponential backoff

class CreateAccountJob < ApplicationJob
  queue_as :critical
  retry_on StandardError, wait: :polynomially_longer, attempts: 3

  # Special handling for rate-limiting errors with longer backoff
  retry_on GoatService::RateLimitError, wait: :polynomially_longer, attempts: 5

  # Don't retry account exists errors - they require manual intervention
  discard_on GoatService::AccountExistsError

  # Don't retry when the email is already registered on the target - the user must act
  discard_on GoatService::EmailTakenError

  # Don't retry invalid invite code errors - user needs to start a new migration
  discard_on GoatService::InvalidInviteCodeError

  def perform(migration_id)
    migration = Migration.find(migration_id)

    Rails.logger.info("[CreateAccountJob] Starting for migration #{migration.token} (DID: #{migration.did})")

    # Idempotency check: Skip if already past this stage
    unless ['pending_account', 'backup_ready'].include?(migration.status)
      Rails.logger.info("[CreateAccountJob] Migration #{migration.token} is already at status '#{migration.status}', skipping account creation")
      return
    end

    # Track job attempt
    migration.start_job_attempt!('CreateAccountJob', 3, executions)

    # Update timestamp
    migration.progress_data ||= {}
    migration.progress_data['account_creation_started_at'] = Time.current.iso8601
    migration.save!

    # Create GoatService instance
    goat = GoatService.new(migration)

    # Step 0: the spaces guard (EUR-636). Before anything is written to the
    # new PDS: a half-made account there would block a later attempt, and the
    # files would spend its upload quota.
    return if stopped_for_spaces?(migration, goat)

    # Check migration type
    if migration.returning_to_existing_pds?
      # Migration IN: Returning to existing bsky.social account - just verify login
      Rails.logger.info("[CreateAccountJob] Migration type: migration_in (returning to existing PDS)")
      Rails.logger.info("[CreateAccountJob] Verifying access to existing account on new PDS: #{migration.new_pds_host}")

      # Step 1: Login to old PDS first (we'll need this for data export)
      Rails.logger.info("[CreateAccountJob] Logging in to old PDS: #{migration.old_pds_host}")
      goat.login_old_pds

      # Step 2: Verify we can access the existing account on new PDS
      Rails.logger.info("[CreateAccountJob] Verifying access to existing account on new PDS")
      account_status = goat.verify_existing_account_access

      if account_status[:deactivated]
        Rails.logger.info("[CreateAccountJob] Existing account is deactivated, will be reactivated during migration")
      else
        Rails.logger.info("[CreateAccountJob] Existing account is active, will import data and update")
      end

      Rails.logger.info("[CreateAccountJob] Successfully verified access to existing account on #{migration.new_pds_host}")
    elsif migration.reusing_account? && (account_status = goat.check_account_exists_on_new_pds)[:exists]
      # An earlier migration created the account and stopped before the PLC
      # step (EUR-735); this one holds its password. createAccount would only
      # fail on it (handle taken, repo already exists), so log in instead.
      # (If the account is gone meanwhile, the branch below creates it again.)
      Rails.logger.info("[CreateAccountJob] Reusing the account #{migration.progress_data['account_reused_from']} created on #{migration.new_pds_host}")
      unless account_status[:deactivated]
        raise GoatService::AccountExistsError,
              "The account an earlier migration created on #{migration.new_pds_host} is active; " \
              "cannot move into it. DID: #{migration.did}"
      end
      goat.login_old_pds
      goat.login_new_pds
    else
      # Migration OUT: Creating new account on different PDS
      Rails.logger.info("[CreateAccountJob] Migration type: migration_out (creating new account on PDS)")

      # Step 1: Login to old PDS
      Rails.logger.info("[CreateAccountJob] Logging in to old PDS: #{migration.old_pds_host}")
      goat.login_old_pds

      # Step 2: Get service auth token for new PDS
      Rails.logger.info("[CreateAccountJob] Getting service auth token for new PDS")
      new_pds_did = goat.send(:get_new_pds_service_did)
      service_auth_token = goat.get_service_auth_token(new_pds_did)

      # Step 3: Create account on new PDS with existing DID
      Rails.logger.info("[CreateAccountJob] Creating deactivated account on new PDS: #{migration.new_pds_host}")
      goat.create_account_on_new_pds(service_auth_token)
    end

    # Step 4: Update progress data
    migration.progress_data['account_created_at'] = Time.current.iso8601
    migration.progress_data['migration_type'] = migration.migration_type
    migration.progress_data['new_pds_did'] = new_pds_did if defined?(new_pds_did)
    migration.save!

    # Step 5: Advance to next stage
    Rails.logger.info("[CreateAccountJob] Account created successfully, advancing to pending_repo")
    migration.advance_to_pending_repo!

    Rails.logger.info("[CreateAccountJob] Completed successfully for migration #{migration.token}")

  rescue Migration::Aborted => e
    # Cancelled, failed or completed underneath us - stop without retrying
    Rails.logger.warn("[CreateAccountJob] #{e.message}")

  rescue ActiveRecord::RecordNotFound => e
    Rails.logger.error("[CreateAccountJob] Migration not found: #{migration_id}")
    # Don't retry if migration doesn't exist

  rescue GoatService::RateLimitError => e
    Rails.logger.warn("[CreateAccountJob] Rate limit hit for migration #{migration&.token}: #{e.message}")
    Rails.logger.warn("[CreateAccountJob] Will retry with exponential backoff")
    migration&.update(last_error: "Rate limit: #{e.message}")
    raise  # Re-raise to trigger ActiveJob retry with polynomially_longer backoff

  rescue GoatService::AuthenticationError => e
    Rails.logger.error("[CreateAccountJob] Authentication failed for migration #{migration&.token}: #{e.message}")
    handle_error(migration, e)

  rescue GoatService::NetworkError => e
    Rails.logger.error("[CreateAccountJob] Network error for migration #{migration&.token}: #{e.message}")
    handle_error(migration, e)

  rescue GoatService::InvalidInviteCodeError => e
    Rails.logger.error("[CreateAccountJob] Invalid invite code for migration #{migration&.token}: #{e.message}")
    if migration
      migration.mark_failed!(
        "The invite code provided for #{migration.new_pds_host} is invalid, expired, or has already been used. " \
        "Please start a new migration with a valid invite code.",
        error_code: :invite_code
      )

      begin
        MigrationMailer.invalid_invite_code(migration).deliver_later
        Rails.logger.info("[CreateAccountJob] Sent invalid invite code notification email to #{migration.email}")
      rescue => email_error
        Rails.logger.error("[CreateAccountJob] Failed to send invalid invite code notification: #{email_error.message}")
      end
    end
    raise

  rescue GoatService::EmailTakenError => e
    Rails.logger.error("[CreateAccountJob] Email already taken for migration #{migration&.token}: #{e.message}")
    if migration
      # The wizard takes the email from the old account and locks the field, so
      # "use a different address" is not something the user can do here.
      migration.mark_failed!(
        "#{e.message} Sign in to that account on #{migration.new_pds_host} and delete it or change its " \
        "email address, then start a new migration.",
        error_code: :email_taken
      )

      begin
        MigrationMailer.migration_failed(migration).deliver_later
        Rails.logger.info("[CreateAccountJob] Sent email-taken failure notification to #{migration.email}")
      rescue => email_error
        Rails.logger.error("[CreateAccountJob] Failed to send email-taken notification: #{email_error.message}")
      end
    end
    # Re-raise to trigger discard_on (no retries - the user has to act)
    raise

  rescue GoatService::AccountExistsError => e
    Rails.logger.error("[CreateAccountJob] Account exists error for migration #{migration&.token}: #{e.message}")
    # This is a special case - account already exists (likely from failed previous migration)
    # Mark as failed and send notification email to user
    if migration
      contact_email = migration.target_pds_contact_email.presence || ENV.fetch('SUPPORT_EMAIL', 'support@example.com')

      migration.mark_failed!(
        "Orphaned account exists on target PDS (#{migration.new_pds_host}). " \
        "Please contact the PDS provider at #{contact_email} to remove the orphaned account. " \
        "Include your migration token (#{migration.token}) and DID (#{migration.did}) in your request. " \
        "Once removed, you can retry this migration.",
        error_code: :account_exists
      )

      # Send orphaned account error email to user
      begin
        MigrationMailer.orphaned_account_error(migration).deliver_later
        Rails.logger.info("[CreateAccountJob] Sent orphaned account error notification email to #{migration.email}")
      rescue => email_error
        Rails.logger.error("[CreateAccountJob] Failed to send orphaned account notification: #{email_error.message}")
      end
    end
    # Re-raise to trigger discard_on (prevents subsequent jobs from running)
    raise

  rescue GoatService::GoatError => e
    Rails.logger.error("[CreateAccountJob] Goat error for migration #{migration&.token}: #{e.message}")
    handle_error(migration, e)

  rescue StandardError => e
    Rails.logger.error("[CreateAccountJob] Unexpected error for migration #{migration&.token}: #{e.message}")
    Rails.logger.error(e.backtrace.join("\n"))
    handle_error(migration, e)
  end

  private

  # From 1 December 2026 an account can have spaces. While eu-haul doesn't
  # move them (EuroskyConfig.move_spaces? off), an account that has some
  # must not move: the spaces it runs would stop working for every member,
  # and its records in other spaces would look deleted. Stops it before the
  # PLC step, the point of no return, so the account keeps working on the
  # old PDS. A failed spaces call raises and is retried like any other; an
  # answer that says neither "these spaces" nor "no spaces here" stops the
  # migration (fail closed).
  def stopped_for_spaces?(migration, goat)
    return false if EuroskyConfig.move_spaces?

    goat.login_old_pds
    spaces = begin
      goat.list_spaces(:old)
    rescue GoatService::SpacesUnsupportedError
      []
    rescue GoatService::SpacesCheckFailedError => e
      Rails.logger.warn("[CreateAccountJob] #{migration.token}: #{e.message}; stopping")
      migration.mark_failed!(e.message, error_code: :spaces_check_failed)
      notify_spaces_stop(migration)
      return true
    end
    migration.merge_progress!('spaces_total' => spaces.length, 'spaces_checked_at' => Time.current.iso8601)
    return false if spaces.empty?

    Rails.logger.warn("[CreateAccountJob] #{migration.token} has #{spaces.length} spaces and the spaces move is off; stopping")
    migration.mark_failed!(
      "Spaces not moved yet: the account has #{spaces.length} spaces, and this eu-haul does not move spaces yet",
      error_code: :spaces_not_moved
    )
    notify_spaces_stop(migration)
    true
  end

  def notify_spaces_stop(migration)
    MigrationMailer.migration_failed(migration).deliver_later
  rescue StandardError => e
    Rails.logger.error("[CreateAccountJob] Failed to queue the spaces notice for #{migration.token}: #{e.message}")
  end

  def handle_error(migration, error)
    return unless migration

    # Update retry count
    migration.reload
    current_retry = executions - 1 # executions is 1-based, we need 0-based

    if current_retry >= 2 # 0, 1, 2 = 3 attempts total
      # All retries exhausted, mark as failed and send notification
      Rails.logger.error("[CreateAccountJob] All retries exhausted for migration #{migration.token}, marking as failed")
      migration.mark_failed!(error.message, error_code: :generic)

      # Send failure notification email
      begin
        MigrationMailer.migration_failed(migration).deliver_later
        Rails.logger.info("[CreateAccountJob] Sent failure notification email to #{migration.email}")
      rescue => email_error
        Rails.logger.error("[CreateAccountJob] Failed to send failure notification: #{email_error.message}")
      end
    else
      # Will retry, just log the error and increment attempt counter
      Rails.logger.info("[CreateAccountJob] Will retry (attempt #{current_retry + 1}/3) for migration #{migration.token}")
      migration.update(last_error: error.message)
      migration.increment_job_attempt!
      raise error # Re-raise to trigger ActiveJob retry
    end
  end
end
