# frozen_string_literal: true

class ApplicationController < ActionController::Base
  layout :workspace_layout
  rescue_from TimeRules::FeatureDisabled, with: :time_feature_disabled
  before_action :reject_preview_mutation
  before_action :enforce_workspace_hostname
  before_action :set_current_context
  around_action :use_business_zone
  around_action :switch_locale
  before_action :require_login
  before_action :identify_trace_session
  before_action :enforce_instance_support_access
  before_action :enforce_workspace_location
  before_action :enforce_customer_support_access
  before_action :load_last_sync
  before_action :restrict_employee_workspace

  private

  # Hands the action's facts (actor, rejected forms, denials, uploads) to the request log.
  def append_info_to_payload(payload)
    super
    payload[:ops] = OpsLog::ControllerContext.capture(self)
  end

  # A preview flag must never fall through to a real write, even for a linked admin.
  def reject_preview_mutation
    head :forbidden if params[:preview].to_s == '1' && !request.get? && !request.head?
  end

  # Deny unlisted modules even if a new controller omits its permission check.
  def restrict_employee_workspace
    return unless Current.user&.employee?
    response.headers['Cache-Control'] = 'no-store'
    if controller_path == 'home' && action_name == 'index'
      return redirect_to ctrax_pos_path
    end

    allowed = case controller_path
    when 'learning'
      %w[index show complete preferences welcome onboard].include?(action_name)
    when 'lms/courses', 'lms/lessons' # the Learning center: a staff account reads its own courses and answers its own quizzes
      %w[index show badge quiz].include?(action_name)
    when 'sessions', 'oauth', 'employee_app', 'employee_workspace', 'employee_pay', 'employee_training', 'employee_preview', 'customer_displays', 'feedback_reports',
      'employee_trades', 'employee_availability', # time & pay: schedule
      'next_things', # the Next thing to do bar: an employee sees only their own tasks there (NextThings)
      'employee_notifications', 'native/push_devices', # time & pay: ios — own notification choices and push devices
      'account_deletions', # App Store 5.1.1(v): every account, staff included, can delete itself from the app
      'native/configurations' # the app's navigation rules: public JSON, served signed out too
      true
    when 'employee_access'
      %w[edit update].include?(action_name)
    when 'projects/tasks'
      %w[index show update transition move approved_request].include?(action_name)
    when 'projects/task_comments'
      action_name == 'create'
    when 'projects/task_checklist_items'
      %w[create update destroy].include?(action_name)
    when 'projects/task_time_entries'
      %w[create destroy].include?(action_name)
    when 'projects/task_attachments'
      %w[create show destroy].include?(action_name)
    when 'notifications'
      %w[index show read_all].include?(action_name)
    when 'projects/guides'
      action_name == 'show'
    when 'receipts'
      %w[index new create show edit update download submit reopen].include?(action_name)
    when 'people/timesheets'
      %w[index show new create edit update destroy submit reopen import_shifts add_entry update_entry remove_entry].include?(action_name) ||
        (%w[approve reject].include?(action_name) && People::TimesheetPolicy.assigned_demos(Current.user).where(id: params[:id]).exists?)
    when 'people/punch_history', 'people/time_keeping'
      action_name == 'index'
    when 'people/square_timesheets', 'people/ctrax_timesheets'
      %w[index show].include?(action_name)
    when 'time_clock'
      %w[index clock_in clock_out request_correction fix_clock_out start_break end_break].include?(action_name)
    when 'pin_clock' # time & pay: clock — the PIN pad; the service only accepts the signed-in person's own PIN here
      true
    when 'point_of_sale', 'ctrax_pos'
      %w[index quote].include?(action_name)
    when 'pos_displays', 'pos_checkouts', 'pos_event_registers', # event register: the recorder checks the event's staff list
      'native/reader_attempts' # phone card reader payments: gated again by the feature flag and can_use_pos?
      true
    when 'pos_event_sales'
      %w[create receipt].include?(action_name)
    else
      false
    end
    return if allowed

    response.headers['Cache-Control'] = 'no-store'
    if request.format.html?
      redirect_to employee_app_path, alert: 'Your account can use POS, your own time records and assigned tasks.'
    else
      head :forbidden
    end
  end

  # A fixed, permission-checked landing page keeps personal defaults separate from roles.
  def sign_in_landing_path(user)
    return workspace_path if !WorkspaceNode.isolated? && WorkspaceDeployment.exists?(tenant_id: user.tenant_id)
    return employee_app_path if user.employee?
    return books_check_path if user.dashboard_config_hash['start_page'] == 'bookkeeping' && user.can?('reports.read')

    return platform_path if user.super_admin?

    root_path
  end

  def workspace_layout
    Current.user&.employee? ? 'employee' : 'application'
  end

  def enforce_workspace_hostname
    return unless WorkspaceNode.isolated?
    head :misdirected_request unless request.host == ENV['RUPERT_INSTANCE_HOSTNAME']
  end

  def enforce_workspace_location
    return unless Current.user && !WorkspaceNode.isolated? && WorkspaceDeployment.exists?(tenant_id: Current.user.tenant_id)
    return if %w[workspaces billing support_access sessions oauth instance_sessions].include?(controller_path)
    redirect_to workspace_path
  end

  def enforce_instance_support_access
    return unless WorkspaceNode.isolated? && session[:auth_method] == 'instance_support'
    return if controller_path == 'sessions' && action_name == 'destroy'
    allowed = request.get? && CustomerSupportAccess::READ_CONTROLLERS.include?(controller_path)
    begin
      allowed &&= WorkspaceNode.check_support(session[:instance_support_grant_id], session[:instance_support_user_id], "#{controller_path}##{action_name}")['active'] == true
    rescue RupertBilling::Error
      allowed = false
    end
    render plain: 'Customer support permission is missing, expired or revoked.', status: :forbidden unless allowed
  end

  def enforce_customer_support_access
    actor = Current.user
    tenant = Current.tenant
    return unless actor&.super_admin? && tenant && actor.tenant_id != tenant.id
    return if (controller_path == 'platform' && action_name == 'leave_support') || (controller_path == 'sessions' && action_name == 'destroy')
    response.headers['Cache-Control'] = 'no-store'
    grant = CustomerSupportAccess.grant_for(actor: actor, tenant: tenant)
    allowed = grant && request.get? && CustomerSupportAccess::READ_CONTROLLERS.include?(controller_path)
    CustomerSupportAccess.record!(actor: actor, tenant: tenant, grant: grant,
      action: allowed ? 'viewed' : 'denied', resource: "#{controller_path}##{action_name}")
    unless allowed
      render html: view_context.safe_join([
        view_context.content_tag(:p, 'Customer permission is required. Support grants allow selected read-only screens only.'),
        view_context.button_to('Leave support session', leave_platform_support_path, method: :delete)
      ]), status: :forbidden
    end
  end

  # Bind every role to its authenticated credentials. Legacy administrator cookies
  # must not outlive an account-link correction or password reset.
  def start_browser_session(user, method:, google_email: nil, google_identity: nil)
    reset_session
    session[:user_id] = user.id
    session[:auth_method] = method
    # When this sign-in happened: sensitive actions (the backup recovery kit) ask for a recent one.
    session[:authenticated_at] = Time.current.to_i
    session[:authentication_fingerprint] = Digest::SHA256.hexdigest(user.password_digest)
    if method == 'google'
      session[:google_login_email] = google_email
      session[:google_login_identity_id] = google_identity.id if google_identity
    end
  end

  def valid_browser_session?(user)
    return false unless session[:authentication_fingerprint] == Digest::SHA256.hexdigest(user.password_digest)
    return true unless session[:auth_method] == 'google'

    email = session[:google_login_email]
    if session[:google_login_identity_id]
      GoogleLoginIdentity.exists?(id: session[:google_login_identity_id], email: email, user_id: user.id)
    else
      email.present? && email == user.email
    end
  end

  # Every request runs on the workspace's clock (Tenant#time_zone, else the instance default), so
  # "today", week and pay-period boundaries and displayed times are the business's, not the server's.
  def use_business_zone(&)
    name = Current.tenant&.time_zone.presence
    return yield unless name

    Time.use_zone(BusinessClock.display_zone(name), &)
  end

  # A time feature an administrator turned off (Settings → Time rules).
  def time_feature_disabled(error)
    respond_to do |format|
      format.html { redirect_to(Current.user&.employee? || controller_path.start_with?('employee_') ? employee_app_path : root_path, alert: error.message) }
      format.any { render json: { ok: false, error: 'feature_disabled', feature: error.feature, message: error.message }, status: :forbidden }
    end
  end

  def require_time_feature(*names)
    names.each { |name| TimeRules.require_feature!(name) }
  end

  # Staff-facing pages render in the worker's language (People::Employee#locale, 'en' or 'es');
  # management pages stay in English. The locale never comes from the request.
  def switch_locale(&)
    locale = Current.user && localized_controller? && I18n.available_locales.include?(worker_locale) ? worker_locale : I18n.default_locale
    I18n.with_locale(locale, &)
  end

  # Only staff-facing controllers read the worker's language (one small query, cached in the session
  # until the worker changes it); management and preview pages never touch the staff record for this.
  LOCALIZED_CONTROLLERS = %w[employee_app employee_workspace employee_pay employee_training time_clock pin_clock employee_trades
                             employee_notifications notifications].freeze

  def localized_controller?
    return false if params[:preview].present? || controller_path == 'employee_preview'

    Current.user.employee? || LOCALIZED_CONTROLLERS.include?(controller_path) || controller_path.start_with?('api/v1/employee')
  end

  def worker_locale
    @worker_locale ||= (session[:worker_locale].presence ||
      session[:worker_locale] = (People::Employee.where(tenant_id: Current.tenant_id, user_id: Current.user&.id).pick(:locale).presence || 'en')).to_sym
  end

  def set_current_context
    Current.user = session[:user_id] ? User.find_by(id: session[:user_id]) : nil
    if Current.user && !valid_browser_session?(Current.user)
      reset_session
      Current.user = nil
    end

    if WorkspaceNode.isolated?
      Current.tenant = Tenant.find_by(id: ENV['RUPERT_TENANT_ID'])
      if Current.user && Current.user.tenant_id != Current.tenant&.id
        reset_session
        Current.user = nil
      end
    elsif Current.user&.super_admin?
      # Super admins are platform-wide and may scope to any store via its
      # subdomain; fall back to their own tenant when the host has no matching
      # subdomain so tenant-scoped data (syncs, inventory, etc.) isn't hidden.
      Current.tenant = Tenant.find_by(id: session[:support_tenant_id]) || Tenant.find_by(subdomain: request.subdomain) || Current.user.tenant
    else
      Current.tenant = Current.user&.tenant
      Current.tenant ||= Tenant.find_by(subdomain: request.subdomain) if Current.user.nil?
    end
  end

  def require_login
    if Current.user && !Current.user.active?
      session.delete(:user_id)
      Current.user = nil
      return redirect_to(login_path, alert: 'This account has been deactivated. Contact an admin.')
    end
    if Current.user && (Current.user.tenant&.status != 'active' || Current.tenant&.status != 'active')
      session.delete(:user_id)
      Current.user = nil
      return render(plain: 'This workspace is inactive. Contact the platform administrator.', status: :forbidden)
    end
    return redirect_to(setup_path) if Current.user.nil? && !Tenant.exists?

    redirect_to(login_path, alert: 'Please sign in') unless Current.user
  end

  # Names the browser session for RequestTrace so the ladybug report can include
  # this session's recent server lines and queries. The key is random and
  # carries no user data.
  def identify_trace_session
    return unless Current.user

    session[:trace_key] ||= SecureRandom.hex(8)
    request.env[RequestTrace::KEY] = session[:trace_key]
  end

  def load_last_sync
    @last_sync = Current.user&.active? && Current.user.can?('sync.read') ? SyncRun.order(startedAt: :desc).first : nil
  end
end
