# frozen_string_literal: true

require "digest"

module RequestThrottling
  AUTHENTICATED_ACTOR_TYPES = %w[user monitor].freeze
  UPTIME_MONITOR_HEADER = "X-Uptime-Monitor-Token"
  DEFAULT_UPTIME_MONITOR_PATHS = ["/"].freeze

  Rule = Struct.new(
    :name,
    :limit,
    :period,
    :actor_type,
    :escalates_to_permanent_block,
    :escalation_threshold,
    :escalation_period,
    :temporary_block_threshold,
    :temporary_block_period,
    keyword_init: true
  )

  Actor = Struct.new(:type, :key, :user, :ip_address, keyword_init: true) do
    def authenticated?
      RequestThrottling::AUTHENTICATED_ACTOR_TYPES.include?(type)
    end
  end

  Decision = Struct.new(:status, :rule, :actor, :retry_after, :limit, :request_count, keyword_init: true) do
    def allowed?
      status == :allow
    end

    def throttled?
      status == :throttle
    end

    def temporarily_blocked?
      status == :temporary_block
    end

    def blocked?
      status == :block
    end

    def rate_limited?
      throttled? || temporarily_blocked?
    end
  end

  module_function

  def enabled?
    default = !Rails.env.test?
    ActiveModel::Type::Boolean.new.cast(ENV.fetch("REQUEST_THROTTLING_ENABLED", default))
  end

  def rules_for(request, actor:)
    return [] unless enabled?
    return [] if ignored_path?(request.path)

    applicable_rules = []
    applicable_rules << auth_rule(actor) if auth_path?(request.path)
    applicable_rules << games_rule(request.path, actor)
    applicable_rules << slow_guest_browse_rule(request.path, actor)
    applicable_rules << global_rule(actor)
    applicable_rules.compact
  end

  def build_actor(request, env)
    user = env["warden"]&.user(:user)
    ip_address = request.remote_ip.to_s.presence || "unknown"
    return Actor.new(type: "user", key: "user:#{user.id}", user:, ip_address:) if user.present?

    return Actor.new(type: "monitor", key: "monitor:uptime", ip_address:) if uptime_monitor_authenticated?(request)

    Actor.new(type: "ip", key: "ip:#{ip_address}", ip_address:)
  end

  def active_permanent_blocked?(ip_address)
    redis.get(permanent_block_key(ip_address)).present?
  rescue StandardError => e
    Rails.logger.error("[request_throttling] permanent block lookup failed: #{e.class}: #{e.message}")
    false
  end

  def lift_permanent_block!(event)
    return false unless event.permanent? && event.actor_type == "ip"

    redis.del(permanent_block_key(event.ip_address))
    event.update!(lifted_at: Time.current)
  rescue StandardError => e
    Rails.logger.error("[request_throttling] block lift failed: #{e.class}: #{e.message}")
    false
  end

  def manually_block_ip!(ip_address)
    normalized_ip = ip_address.to_s.strip
    return false if normalized_ip.blank?

    now = Time.current
    redis.set(permanent_block_key(normalized_ip), now.iso8601)

    event = RequestThrottleEvent.where(
      event_type: "block",
      rule_name: "manual_admin_block",
      actor_type: "ip",
      actor_key: "ip:#{normalized_ip}",
      ip_address: normalized_ip,
      request_method: "MANUAL",
      request_path: "*",
      permanent: true,
      lifted_at: nil
    ).order(last_seen_at: :desc).first

    if event&.current?(now)
      event.update!(
        last_seen_at: now,
        hit_count: event.hit_count + 1,
        peak_count: [event.peak_count, 1].max
      )
      return event
    end

    RequestThrottleEvent.create!(
      event_type: "block",
      rule_name: "manual_admin_block",
      actor_type: "ip",
      actor_key: "ip:#{normalized_ip}",
      ip_address: normalized_ip,
      request_method: "MANUAL",
      request_path: "*",
      limit_value: 1,
      period_seconds: 1.day.to_i,
      hit_count: 1,
      peak_count: 1,
      permanent: true,
      started_at: now,
      last_seen_at: now,
      expires_at: nil
    )
  rescue StandardError => e
    Rails.logger.error("[request_throttling] manual block failed: #{e.class}: #{e.message}")
    false
  end

  def redis
    $redis
  end

  def authenticated_api_rule
    @authenticated_api_rule ||= Rule.new(
      name: "api_games_authenticated",
      limit: env_int("REQUEST_THROTTLE_API_AUTH_LIMIT", 120),
      period: env_int("REQUEST_THROTTLE_API_AUTH_PERIOD", 60),
      actor_type: "user",
      escalates_to_permanent_block: false,
      escalation_threshold: 0,
      escalation_period: 0,
      temporary_block_threshold: 0,
      temporary_block_period: 0
    )
  end

  def authenticated_global_rule
    @authenticated_global_rule ||= Rule.new(
      name: "global_authenticated",
      limit: env_int("REQUEST_THROTTLE_GLOBAL_AUTH_LIMIT", 300),
      period: env_int("REQUEST_THROTTLE_GLOBAL_AUTH_PERIOD", 60),
      actor_type: "user",
      escalates_to_permanent_block: false,
      escalation_threshold: 0,
      escalation_period: 0,
      temporary_block_threshold: 0,
      temporary_block_period: 0
    )
  end

  def unauthenticated_global_rule
    @unauthenticated_global_rule ||= Rule.new(
      name: "global_unauthenticated",
      limit: env_int("REQUEST_THROTTLE_GLOBAL_GUEST_LIMIT", 120),
      period: env_int("REQUEST_THROTTLE_GLOBAL_GUEST_PERIOD", 60),
      actor_type: "ip",
      escalates_to_permanent_block: true,
      escalation_threshold: env_int("REQUEST_THROTTLE_GUEST_BLOCK_THRESHOLD", 10),
      escalation_period: env_int("REQUEST_THROTTLE_GUEST_BLOCK_PERIOD", 24.hours.to_i),
      temporary_block_threshold: 0,
      temporary_block_period: 0
    )
  end

  def authenticated_auth_rule
    @authenticated_auth_rule ||= Rule.new(
      name: "auth_authenticated",
      limit: env_int("REQUEST_THROTTLE_AUTH_AUTH_LIMIT", 30),
      period: env_int("REQUEST_THROTTLE_AUTH_AUTH_PERIOD", 60),
      actor_type: "user",
      escalates_to_permanent_block: false,
      escalation_threshold: 0,
      escalation_period: 0,
      temporary_block_threshold: 0,
      temporary_block_period: 0
    )
  end

  def unauthenticated_auth_rule
    @unauthenticated_auth_rule ||= Rule.new(
      name: "auth_unauthenticated",
      limit: env_int("REQUEST_THROTTLE_AUTH_GUEST_LIMIT", 20),
      period: env_int("REQUEST_THROTTLE_AUTH_GUEST_PERIOD", 60),
      actor_type: "ip",
      escalates_to_permanent_block: true,
      escalation_threshold: env_int("REQUEST_THROTTLE_GUEST_BLOCK_THRESHOLD", 10),
      escalation_period: env_int("REQUEST_THROTTLE_GUEST_BLOCK_PERIOD", 24.hours.to_i),
      temporary_block_threshold: env_int("REQUEST_THROTTLE_AUTH_GUEST_TEMP_BLOCK_THRESHOLD", 3),
      temporary_block_period: env_int("REQUEST_THROTTLE_AUTH_GUEST_TEMP_BLOCK_PERIOD", 1.hour.to_i)
    )
  end

  def unauthenticated_api_rule
    @unauthenticated_api_rule ||= Rule.new(
      name: "api_games_unauthenticated",
      limit: env_int("REQUEST_THROTTLE_API_GUEST_LIMIT", 8),
      period: env_int("REQUEST_THROTTLE_API_GUEST_PERIOD", 60),
      actor_type: "ip",
      escalates_to_permanent_block: true,
      escalation_threshold: env_int("REQUEST_THROTTLE_GUEST_BLOCK_THRESHOLD", 10),
      escalation_period: env_int("REQUEST_THROTTLE_GUEST_BLOCK_PERIOD", 24.hours.to_i),
      temporary_block_threshold: 0,
      temporary_block_period: 0
    )
  end

  def authenticated_web_index_rule
    @authenticated_web_index_rule ||= Rule.new(
      name: "profile_games_index_authenticated",
      limit: env_int("REQUEST_THROTTLE_WEB_INDEX_AUTH_LIMIT", 60),
      period: env_int("REQUEST_THROTTLE_WEB_INDEX_AUTH_PERIOD", 60),
      actor_type: "user",
      escalates_to_permanent_block: false,
      escalation_threshold: 0,
      escalation_period: 0,
      temporary_block_threshold: 0,
      temporary_block_period: 0
    )
  end

  def unauthenticated_web_index_rule
    @unauthenticated_web_index_rule ||= Rule.new(
      name: "profile_games_index_unauthenticated",
      limit: env_int("REQUEST_THROTTLE_WEB_INDEX_GUEST_LIMIT", 15),
      period: env_int("REQUEST_THROTTLE_WEB_INDEX_GUEST_PERIOD", 60),
      actor_type: "ip",
      escalates_to_permanent_block: true,
      escalation_threshold: env_int("REQUEST_THROTTLE_GUEST_BLOCK_THRESHOLD", 10),
      escalation_period: env_int("REQUEST_THROTTLE_GUEST_BLOCK_PERIOD", 24.hours.to_i),
      temporary_block_threshold: 0,
      temporary_block_period: 0
    )
  end

  def authenticated_web_show_rule
    @authenticated_web_show_rule ||= Rule.new(
      name: "profile_games_show_authenticated",
      limit: env_int("REQUEST_THROTTLE_WEB_SHOW_AUTH_LIMIT", 120),
      period: env_int("REQUEST_THROTTLE_WEB_SHOW_AUTH_PERIOD", 60),
      actor_type: "user",
      escalates_to_permanent_block: false,
      escalation_threshold: 0,
      escalation_period: 0,
      temporary_block_threshold: 0,
      temporary_block_period: 0
    )
  end

  def unauthenticated_web_show_rule
    @unauthenticated_web_show_rule ||= Rule.new(
      name: "profile_games_show_unauthenticated",
      limit: env_int("REQUEST_THROTTLE_WEB_SHOW_GUEST_LIMIT", 30),
      period: env_int("REQUEST_THROTTLE_WEB_SHOW_GUEST_PERIOD", 60),
      actor_type: "ip",
      escalates_to_permanent_block: true,
      escalation_threshold: env_int("REQUEST_THROTTLE_GUEST_BLOCK_THRESHOLD", 10),
      escalation_period: env_int("REQUEST_THROTTLE_GUEST_BLOCK_PERIOD", 24.hours.to_i),
      temporary_block_threshold: 0,
      temporary_block_period: 0
    )
  end

  def unauthenticated_public_profile_browse_slow_rule
    @unauthenticated_public_profile_browse_slow_rule ||= Rule.new(
      name: "public_profile_browse_unauthenticated_slow",
      limit: env_int("REQUEST_THROTTLE_PUBLIC_PROFILE_BROWSE_GUEST_LIMIT", 200),
      period: env_int("REQUEST_THROTTLE_PUBLIC_PROFILE_BROWSE_GUEST_PERIOD", 1.day.to_i),
      actor_type: "ip",
      escalates_to_permanent_block: true,
      escalation_threshold: env_int("REQUEST_THROTTLE_GUEST_BLOCK_THRESHOLD", 10),
      escalation_period: env_int("REQUEST_THROTTLE_GUEST_BLOCK_PERIOD", 24.hours.to_i),
      temporary_block_threshold: 0,
      temporary_block_period: 0
    )
  end

  def env_int(name, fallback)
    Integer(ENV.fetch(name, fallback))
  rescue ArgumentError, TypeError
    fallback
  end

  def uptime_monitor_authenticated?(request)
    token = ENV["UPTIME_MONITOR_TOKEN"].to_s
    presented_token = request.headers[UPTIME_MONITOR_HEADER].to_s

    return false unless uptime_monitor_path?(request)
    return false if token.blank? || presented_token.blank?

    ActiveSupport::SecurityUtils.secure_compare(token_digest(presented_token), token_digest(token))
  end

  def uptime_monitor_path?(request)
    return false unless request.get? || request.head?

    uptime_monitor_paths.include?(request.path)
  end

  def uptime_monitor_paths
    ENV.fetch("UPTIME_MONITOR_PATHS", DEFAULT_UPTIME_MONITOR_PATHS.join(",")).split(",").filter_map do |path|
      normalized_path = path.strip
      normalized_path.presence
    end
  end

  def token_digest(token)
    Digest::SHA256.hexdigest(token)
  end

  def auth_path?(path)
    path.start_with?("/users/sign_in", "/users/sign_up", "/users/password", "/users/confirmation", "/users/unlock")
  end

  def ignored_path?(path)
    path == "/up" || path.start_with?("/assets", "/packs", "/admin", "/karafka", "/rails/active_storage")
  end

  def games_rule(path, actor)
    case path
    when %r{\A/api/v1/games(?:/delete)?\z}, %r{\A/api/v1/games/[^/]+\z}
      actor.authenticated? ? authenticated_api_rule : unauthenticated_api_rule
    when %r{\A/profiles/[^/]+/games\z}
      actor.authenticated? ? authenticated_web_index_rule : unauthenticated_web_index_rule
    when %r{\A/profiles/[^/]+/games/[^/]+\z}
      actor.authenticated? ? authenticated_web_show_rule : unauthenticated_web_show_rule
    end
  end

  def slow_guest_browse_rule(path, actor)
    return if actor.authenticated?

    case path
    when %r{\A/profiles\z}, %r{\A/profiles/[^/]+/games\z}, %r{\A/profiles/[^/]+/games/[^/]+\z}
      unauthenticated_public_profile_browse_slow_rule
    end
  end

  def auth_rule(actor)
    actor.authenticated? ? authenticated_auth_rule : unauthenticated_auth_rule
  end

  def global_rule(actor)
    actor.authenticated? ? authenticated_global_rule : unauthenticated_global_rule
  end

  class Limiter
    def initialize(request:, env:)
      @request = request
      @env = env
      @actor = RequestThrottling.build_actor(request, env)
      @rules = RequestThrottling.rules_for(request, actor: actor)
    end

    def call
      return allow unless rules.any?
      return blocked(fallback_rule) if blocked_ip?
      if (cooldown_rule = active_temporary_block_rule)
        return temporarily_blocked(cooldown_rule, temporary_block_retry_after(cooldown_rule))
      end

      rules.each do |active_rule|
        count = RequestThrottling.redis.incr(counter_key(active_rule))
        RequestThrottling.redis.expire(counter_key(active_rule), active_rule.period) if count == 1
        retry_after = normalized_ttl(RequestThrottling.redis.ttl(counter_key(active_rule)), active_rule)

        next if count <= active_rule.limit

        return block_from_escalation(active_rule, count) if escalate_to_permanent_block?(active_rule, count)
        return temporary_block_from_escalation(active_rule, count) if escalate_to_temporary_block?(active_rule, count)

        log_throttle(active_rule, count, retry_after) if count == active_rule.limit + 1
        return throttle(active_rule, count, retry_after)
      end

      allow
    rescue StandardError => e
      Rails.logger.error("[request_throttling] limiter failure: #{e.class}: #{e.message}")
      allow
    end

    private

    attr_reader :request, :env, :actor, :rules

    def blocked_ip?
      actor.type == "ip" && RequestThrottling.active_permanent_blocked?(actor.ip_address)
    end

    def active_temporary_block_rule
      return unless actor.type == "ip"

      rules.find do |rule|
        temporary_blocks_enabled?(rule) && temporary_block_retry_after(rule).positive?
      end
    end

    def fallback_rule
      rules.first || RequestThrottling.unauthenticated_global_rule
    end

    def temporary_blocks_enabled?(rule)
      rule.temporary_block_threshold.to_i.positive? && rule.temporary_block_period.to_i.positive?
    end

    def escalate_to_permanent_block?(rule, count)
      return false unless actor.type == "ip"
      return false unless rule.escalates_to_permanent_block
      return false unless count == rule.limit + 1

      escalation_value = RequestThrottling.redis.incr(escalation_key(rule))
      RequestThrottling.redis.expire(escalation_key(rule), rule.escalation_period) if escalation_value == 1
      escalation_value >= rule.escalation_threshold
    end

    def escalate_to_temporary_block?(rule, count)
      return false unless actor.type == "ip"
      return false unless temporary_blocks_enabled?(rule)
      return false unless count == rule.limit + 1

      escalation_value = RequestThrottling.redis.incr(temporary_block_escalation_key(rule))
      RequestThrottling.redis.expire(temporary_block_escalation_key(rule), rule.temporary_block_period) if escalation_value == 1
      escalation_value >= rule.temporary_block_threshold
    end

    def block_from_escalation(rule, count)
      RequestThrottling.redis.set(RequestThrottling.permanent_block_key(actor.ip_address), Time.current.iso8601)
      log_block(rule, count)
      blocked(rule)
    end

    def temporary_block_from_escalation(rule, count)
      RequestThrottling.redis.set(temporary_block_key(rule), Time.current.iso8601, ex: rule.temporary_block_period)
      retry_after = temporary_block_retry_after(rule)
      log_temporary_block(rule, count, retry_after)
      temporarily_blocked(rule, retry_after)
    end

    def log_throttle(rule, count, retry_after)
      upsert_event!(
        rule: rule,
        event_type: "throttle",
        count: count,
        expires_at: Time.current + retry_after,
        escalation_value: current_escalation_value(rule)
      )
    end

    def log_block(rule, count)
      upsert_event!(
        rule: rule,
        event_type: "block",
        count: count,
        expires_at: nil,
        escalation_value: current_escalation_value(rule),
        permanent: true
      )
    end

    def log_temporary_block(rule, count, retry_after)
      upsert_event!(
        rule: rule,
        event_type: "block",
        count: count,
        expires_at: Time.current + retry_after,
        escalation_value: current_temporary_block_escalation_value(rule),
        permanent: false
      )
    end

    def current_escalation_value(rule)
      return unless actor.type == "ip"

      RequestThrottling.redis.get(escalation_key(rule)).to_i
    rescue StandardError
      nil
    end

    def current_temporary_block_escalation_value(rule)
      return unless actor.type == "ip"

      RequestThrottling.redis.get(temporary_block_escalation_key(rule)).to_i
    rescue StandardError
      nil
    end

    def upsert_event!(rule:, event_type:, count:, expires_at:, escalation_value:, permanent: false)
      now = Time.current
      event = RequestThrottleEvent.where(
        event_type: event_type,
        rule_name: rule.name,
        actor_key: actor.key,
        request_method: request.request_method,
        request_path: request.path,
        permanent: permanent,
        lifted_at: nil
      ).order(last_seen_at: :desc).first

      if event&.current?(now)
        event.update!(
          last_seen_at: now,
          hit_count: event.hit_count + 1,
          peak_count: [event.peak_count, count].max,
          escalation_value: escalation_value || event.escalation_value
        )
        return event
      end

      RequestThrottleEvent.create!(
        event_type: event_type,
        rule_name: rule.name,
        actor_type: actor.type,
        actor_key: actor.key,
        user: actor.user,
        ip_address: actor.ip_address,
        request_method: request.request_method,
        request_path: request.path,
        limit_value: rule.limit,
        period_seconds: rule.period,
        hit_count: 1,
        peak_count: count,
        escalation_value: escalation_value,
        permanent: permanent,
        started_at: now,
        last_seen_at: now,
        expires_at: expires_at
      )
    end

    def counter_key(rule)
      "request_throttling:counter:#{rule.name}:#{actor.key}"
    end

    def escalation_key(rule)
      "request_throttling:escalation:#{rule.name}:#{actor.ip_address}"
    end

    def temporary_block_key(rule)
      "request_throttling:temporary_block:#{rule.name}:#{actor.ip_address}"
    end

    def temporary_block_escalation_key(rule)
      "request_throttling:temporary_block_escalation:#{rule.name}:#{actor.ip_address}"
    end

    def temporary_block_retry_after(rule)
      ttl = RequestThrottling.redis.ttl(temporary_block_key(rule))
      ttl.positive? ? ttl : 0
    end

    def normalized_ttl(ttl, rule)
      ttl.positive? ? ttl : rule.period
    end

    def allow(count: 0)
      Decision.new(status: :allow, rule: fallback_rule, actor: actor, retry_after: 0, limit: fallback_rule&.limit, request_count: count)
    end

    def throttle(rule, count, retry_after)
      Decision.new(status: :throttle, rule: rule, actor: actor, retry_after: retry_after, limit: rule.limit, request_count: count)
    end

    def blocked(rule)
      Decision.new(status: :block, rule: rule, actor: actor, retry_after: 0, limit: rule.limit, request_count: rule.limit)
    end

    def temporarily_blocked(rule, retry_after)
      Decision.new(status: :temporary_block, rule: rule, actor: actor, retry_after: retry_after, limit: rule.limit, request_count: rule.limit)
    end
  end

  def permanent_block_key(ip_address)
    "request_throttling:blocked_ip:#{ip_address}"
  end

  class Middleware
    def initialize(app)
      @app = app
    end

    def call(env)
      return @app.call(env) unless RequestThrottling.enabled?

      request = ActionDispatch::Request.new(env)
      decision = Limiter.new(request: request, env: env).call
      return @app.call(env) if decision.allowed?

      rate_limited_response(request: request, decision: decision)
    end

    private

    attr_reader :app

    def rate_limited_response(request:, decision:)
      status = decision.blocked? ? 403 : 429
      body = if request.path.start_with?("/api/")
               {
                 error: decision.blocked? ? "Request blocked" : "Rate limit exceeded",
                 retry_after: decision.retry_after,
                 limit: decision.limit,
                 rule: decision.rule.name
               }.to_json
             else
               html_error_page(status)
             end

      headers = {
        "retry-after" => decision.retry_after.to_s,
        "x-ratelimit-limit" => decision.limit.to_s,
        "x-ratelimit-rule" => decision.rule.name
      }
      headers["content-type"] = request.path.start_with?("/api/") ? "application/json" : "text/html; charset=utf-8"

      [status, headers, [body]]
    end

    def html_error_page(status)
      Rails.public_path.join("#{status}.html").read
    rescue StandardError
      "<html><body><h1>#{status}</h1></body></html>"
    end
  end
end
