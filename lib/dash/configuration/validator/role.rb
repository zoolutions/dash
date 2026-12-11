class Dash::Configuration::Validator::Role < Dash::Configuration::Validator
  # The reactive autoscaling keys whose values the example cannot type: a threshold may be
  # an integer or a float, a source decides which keys apply. Dash::Configuration::Role::Scale
  # validates them in full.
  SCALE_RULES = %w[ signal up down ]

  def validate!
    validate_type! config, Array, Hash

    if config.is_a?(Array)
      validate_servers!(config)
    else
      super
      validate_labels!(config["labels"])
      validate_docker_options!(config["options"])
      validate_healthcheck_options!(config["healthcheck"], config["options"])
    end
  end

  private
    # `healthcheck: false` is the explicit opt-out from the readiness gate, so the
    # example's hash shape is not the only legal one.
    def validate_key_override!(key, value)
      case key.to_s
      when "healthcheck"
        case value
        when false then true
        when Hash then false
        else error "should be a hash, or false to accept no readiness gate for this role"
        end
      when "replicas"
        # `replicas: 2` is shorthand for min and max, so the example's hash shape is not
        # the only legal one either.
        case value
        when Integer then true
        when Hash then false
        else error "should be an integer, or a hash with min and max"
        end
      when "workers"
        # Sizes ("900M"), a percentage, a numeric per_cpu and `signals: false` are more
        # than the example can type: Dash::Configuration::Role::Workers validates the values.
        validate_type! value, Hash
        check_unknown_keys! value, example["workers"]
        true
      when *SCALE_RULES
        return false unless context.end_with?("scale/#{key}")

        validate_type! value, Hash
        true
      else
        false
      end
    end

    # Docker takes the last --health-* flag it sees, so overlapping sources would
    # silently pick a winner. Refuse the ambiguity instead.
    def validate_healthcheck_options!(healthcheck, options)
      return if healthcheck.blank?

      if health_option = options&.find { |key, _| key.to_s.start_with?("health-") }
        with_context("healthcheck") do
          error "cannot be combined with options/#{health_option.first}, remove one of them"
        end
      end
    end
end
