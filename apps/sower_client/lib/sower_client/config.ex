defmodule SowerClient.Config do
  @moduledoc """
  Shared configuration for Sower tools (garden, CLI).

  Supports `_file` suffix for reading secrets from files.
  Profile subscriptions require an explicit system equality rule. Service restart units
  and generation retention are local operator settings, indexed separately from
  subscriptions sent to the server.

  Default config location: `~/.config/sower/client.json` or `/etc/sower/client.json`
  """

  use TypedStruct
  alias OpenApiSpex.Schema
  require Logger
  require OpenApiSpex
  require SowerClient.Seed

  @config_file_env "SOWER_CONFIG_FILE"
  @path_setting_keys ["state_directory", "profiles_directory", "admin_socket", "activator_socket"]
  @env_var_pattern ~r/\$(?:([A-Za-z_][A-Za-z0-9_]*)|\{([A-Za-z_][A-Za-z0-9_]*)\})/

  OpenApiSpex.schema(%{
    title: "Config",
    type: :object,
    properties: %{
      access_token: %Schema{
        type: :string,
        description: "Sower access token",
        readOnly: true
      },
      admin_socket: %Schema{
        type: :string,
        description: "Unix socket path for garden admin commands (garden-only)"
      },
      activator_socket: %Schema{
        type: :string,
        default: "/run/sower-activator/activator.sock",
        description: "Unix socket path for privileged activator requests (garden-only)"
      },
      caches: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "Default cache URLs for pushing builds",
        example: ["attic://server:cache"]
      },
      config_path: %Schema{
        type: :string,
        description: "config file path",
        readOnly: true
      },
      endpoint: %Schema{
        type: :string,
        format: :uri,
        description: "Sower server endpoint",
        example: "https://my.sower.dev"
      },
      vm_capacity: SowerClient.Config.VMCapacity,
      name: %Schema{
        type: :string,
        description: "Garden name (garden-only)"
      },
      state_directory: %Schema{
        type: :string,
        description: "Directory where state files are written (garden-only)"
      },
      profiles_directory: %Schema{type: :string, description: "Local native profile root"},
      systemd_scope: %Schema{type: :string, enum: ["system", "user"]},
      restart_units: %Schema{
        type: :object,
        readOnly: true,
        default: %{},
        additionalProperties: %Schema{type: :array, items: %Schema{type: :string}},
        description: "Local restart units indexed by subscription name"
      },
      retention: %Schema{
        type: :object,
        readOnly: true,
        default: %{},
        additionalProperties: %Schema{type: :integer, minimum: 1},
        description: "Local generation limits indexed by subscription name"
      },
      policy: %Schema{
        type: :object,
        additionalProperties: SowerClient.Orchestration.Subscription.Policy,
        default: %{},
        description:
          "Garden-level deployment policy rules keyed by rule name (garden-only). Governs closures pushed directly at this host.",
        nullable: true
      },
      subscriptions: %Schema{
        type: :array,
        items: SowerClient.Orchestration.Subscription,
        default: [],
        description:
          "Subscriptions (garden-only). Configured as a map (name -> config), converted to list during loading."
      },
      timezone: %Schema{
        type: :string,
        description: "IANA timezone used when evaluating garden policy windows (garden-only)",
        nullable: true
      }
    },
    required: []
  })

  @doc """
  Load configuration from file and overrides.
  """
  def load(opts \\ []) do
    Application.ensure_all_started(:logger)

    spec = build_spec()
    skip_config_file = Keyword.get(opts, :skip_config_file, false)
    config_path = resolve_config_path(opts)

    # ensure elixir configs aren't atom-keyed
    config_overrides =
      opts |> Keyword.get(:overrides, %{}) |> Map.new(fn {k, v} -> {to_string(k), v} end)

    defaults()
    |> Map.merge(Keyword.get(opts, :defaults, %{}))
    |> then(fn cfg ->
      if skip_config_file do
        cfg
      else
        cfg
        |> Map.merge(read_config_file(config_path))
        |> then(fn merged ->
          if File.exists?(config_path) do
            Map.put(merged, "config_path", config_path)
          else
            merged
          end
        end)
      end
    end)
    |> Map.merge(config_overrides)
    |> preprocess_subscriptions()
    |> override_with_env()
    |> parse_file_values()
    |> OpenApiSpex.cast_value(spec.components.schemas["Config"], spec)
    |> case do
      {:ok, cfg} ->
        validate_profile_subscriptions!(cfg)
        |> validate_retention!()

      {:error, errors} ->
        Logger.error(msg: "Failed to read configuration", errors: errors)
        Kernel.exit(1)
    end
    |> process_side_effects()
  end

  def defaults() do
    system? = System.get_env("USER") in ["root", "sower-garden"]

    %{
      "name" => default_client_name(),
      "state_directory" => default_state_dir(),
      "profiles_directory" =>
        if(system?,
          do: "/nix/var/nix/profiles/sower",
          else: xdg_path_file(:state, "nix/profiles/sower", nil)
        ),
      "systemd_scope" => if(system?, do: "system", else: "user"),
      "admin_socket" => default_admin_socket(),
      "vm_capacity" => %{},
      "default" => "/var/lib/sower-garden"
    }
  end

  def build_spec do
    %OpenApiSpex.OpenApi{
      info: %OpenApiSpex.Info{title: "Config", version: "1.0.0"},
      paths: %{},
      components: nil
    }
    |> OpenApiSpex.resolve_schema_modules()
    |> OpenApiSpex.add_schemas([__MODULE__])
  end

  def read_config_file(path) do
    if File.exists?(path) do
      path
      |> File.read!()
      |> Jason.decode!()
    else
      Logger.debug(msg: "Config file is missing, using defaults only", file: path)
      %{}
    end
  end

  @doc """
  Resolve config file path from options and environment.

  Config path resolution order:
  1. Explicit `:config_path` option
  2. From env `$SOWER_CONFIG_FILE`
  3. XDG path: `~/.config/sower/client.json` or `/etc/sower/client.json`
  """
  def resolve_config_path(opts) do
    explicit_path = Keyword.get(opts, :config_path)

    path =
      if explicit_path do
        explicit_path
      else
        default_config_path()
      end

    path
    |> expand_path!("config_path")
    |> Path.absname()
  end

  @doc """
  Default config file path.

  Uses `$SOWER_CONFIG_FILE` if set.

  Otherwise, returns `~/.config/sower/client.json` for non-root users,
  `/etc/sower/client.json` for root.
  """
  def default_config_path() do
    System.get_env(
      @config_file_env,
      xdg_config_path("sower", "client.json")
    )
  end

  def default_client_name() do
    hostname =
      case :inet.gethostname() do
        {:ok, value} -> to_string(value)
        _ -> "unknown-host"
      end

    case System.get_env("USER") do
      user when is_binary(user) ->
        user = String.trim(user)

        if user == "" or user == "sower-garden" do
          hostname
        else
          "#{user}@#{hostname}"
        end

      _ ->
        hostname
    end
  end

  def default_state_dir do
    SowerClient.Config.xdg_state_path("sower-garden")
  end

  @doc """
  Default garden admin socket path.

  Mirrors `state_directory` resolution: a user garden binds under
  `$XDG_RUNTIME_DIR/sower-garden`, a system garden under `/run/sower-garden`.
  Nix passes an explicit `admin_socket` for both, so this only covers
  dev / unconfigured runs.
  """
  def default_admin_socket do
    runtime_dir =
      case {System.get_env("USER"), System.get_env("XDG_RUNTIME_DIR")} do
        {user, dir} when user != "root" and is_binary(dir) -> dir
        _ -> "/run"
      end

    Path.join([runtime_dir, "sower-garden", "admin.sock"])
  end

  def xdg_config_path(app_name, filename) do
    system_config = Path.join(["/etc", app_name, filename])

    case System.get_env("USER") do
      user when user != "root" ->
        f = xdg_path_file(:config, app_name, filename)

        if File.exists?(f), do: f, else: system_config

      _ ->
        system_config
    end
  end

  def xdg_state_path(app_name) do
    case System.get_env("USER") do
      user when user != "root" ->
        case System.get_env("STATE_DIRECTORY") do
          nil ->
            xdg_path_file(:state, app_name, nil)

          state ->
            expand_path!(state, "STATE_DIRECTORY")
        end

      _ ->
        Path.join("/var/lib", app_name)
    end
  end

  defp xdg_path_file(:config, app_name, filename) do
    case System.get_env("XDG_CONFIG_HOME", home_default(".config")) do
      nil ->
        nil

      path ->
        path
        |> expand_path!("XDG_CONFIG_HOME")
        |> Path.join(app_name)
        |> Path.join(filename)
    end
  end

  defp xdg_path_file(:state, app_name, _filename) do
    case System.get_env("XDG_STATE_HOME", home_default(".local/state")) do
      nil ->
        nil

      path ->
        path
        |> expand_path!("XDG_STATE_HOME")
        |> Path.join(app_name)
    end
  end

  defp home_default(subdir) do
    case System.get_env("HOME") do
      nil -> nil
      home -> Path.join(home, subdir)
    end
  end

  @doc """
  Parse `_file` suffixes in config keys.

  Converts keys ending in `_file` to their base name and reads the file content.
  For example, `access_token_file: "/path/to/token"` becomes `access_token: "contents"`.
  """
  def parse_file_values(config_map) do
    config_map
    |> expand_known_path_values()
    |> Enum.map(fn {key, value} ->
      key =
        if is_atom(key) do
          Atom.to_string(key)
        else
          key
        end

      if not is_nil(value) and String.ends_with?(key, "_file") do
        real_key = String.trim_trailing(key, "_file")

        if Map.has_key?(config_map, real_key) or
             Map.has_key?(config_map, String.to_existing_atom(real_key)) do
          # Base key exists, skip file read and drop the _file key
          nil
        else
          value =
            value
            |> expand_path!(key)
            |> Path.absname()
            |> File.read!()
            |> String.trim()

          {real_key, value}
        end
      else
        {key, value}
      end
    end)
    |> Enum.reject(&is_nil/1)
    |> Map.new()
  end

  defp expand_known_path_values(config_map) do
    Enum.reduce(config_map, config_map, fn {key, value}, acc ->
      setting_key = to_string(key)

      if setting_key in @path_setting_keys and is_binary(value) do
        Map.put(acc, key, expand_path!(value, setting_key))
      else
        acc
      end
    end)
  end

  defp expand_path!(value, _setting_name) when not is_binary(value), do: value

  defp expand_path!(value, setting_name) do
    value
    |> expand_home_token()
    |> expand_env_tokens(setting_name)
  end

  defp expand_home_token("~"), do: user_home!()

  defp expand_home_token("~/" <> rest) do
    Path.join(user_home!(), rest)
  end

  defp expand_home_token(value), do: value

  defp expand_env_tokens(value, setting_name) do
    Regex.replace(@env_var_pattern, value, fn _full, plain, wrapped ->
      var_name = plain || wrapped

      case System.get_env(var_name) do
        nil ->
          raise ArgumentError,
                "Invalid path for #{setting_name}: missing environment variable #{var_name}"

        env_value ->
          env_value
      end
    end)
  end

  defp user_home!() do
    case System.user_home() do
      nil -> raise ArgumentError, "Cannot expand '~': user home directory is unavailable"
      home -> home
    end
  end

  defp preprocess_subscriptions(%{"subscriptions" => subscriptions} = config)
       when is_map(subscriptions) do
    normalized = Enum.map(subscriptions, fn {name, sub} -> Map.put(sub, "name", name) end)
    preprocess_subscriptions(%{config | "subscriptions" => normalized})
  end

  defp preprocess_subscriptions(%{"subscriptions" => subscriptions} = config)
       when is_list(subscriptions) do
    {subscriptions, {units, retention}} =
      Enum.map_reduce(subscriptions, {%{}, %{}}, fn sub, {units, retention} ->
        sub = sub |> parse_subscription_rules() |> fill_default_subscription_name()
        {sub, units} = pop_restart_units(sub, units)
        {sub, retention} = pop_retention(sub, retention)
        {sub, {units, retention}}
      end)

    config
    |> Map.put("subscriptions", subscriptions)
    |> Map.put("restart_units", units)
    |> Map.put("retention", retention)
  end

  defp preprocess_subscriptions(config), do: Map.drop(config, ["restart_units", "retention"])

  defp pop_restart_units(sub, units) do
    case Map.pop(sub, "restart_units", :absent) do
      {:absent, sub} ->
        {sub, units}

      {values, %{"seed_type" => "service", "name" => name} = sub} ->
        unless is_list(values) && Enum.all?(values, &literal_unit?/1) do
          raise ArgumentError, "#{name}: restart_units must list literal systemd unit names"
        end

        {sub, Map.put(units, name, values)}

      _ ->
        raise ArgumentError, "only service subscriptions may specify restart_units"
    end
  end

  defp pop_retention(sub, retention) do
    case Map.pop(sub, "retention", :absent) do
      {:absent, sub} ->
        {sub, retention}

      {%{"keep_generations" => count} = setting, %{"name" => name, "seed_type" => type} = sub}
      when map_size(setting) == 1 and is_binary(name) and is_integer(count) and count > 0 and
             (type in ["nixos", "home-manager"] or SowerClient.Seed.profile_type?(type)) ->
        {sub, Map.put(retention, name, count)}

      _ ->
        raise ArgumentError,
              "#{sub["name"]}: retention.keep_generations must be a positive integer on a Garden-managed subscription"
    end
  end

  defp literal_unit?(name) when is_binary(name) do
    Regex.match?(~r/\A[A-Za-z0-9_:][A-Za-z0-9_.:@-]*\.[A-Za-z]+\z/, name)
  end

  defp literal_unit?(_), do: false

  @doc "Whether a subscription name is safe to use as a profile directory component."
  def profile_name?(name) do
    is_binary(name) && Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_.@+-]*\z/, name)
  end

  defp validate_profile_subscriptions!(%__MODULE__{} = config) do
    profiles = Enum.filter(config.subscriptions, &SowerClient.Seed.profile_type?(&1.seed_type))

    Enum.reduce(profiles, {MapSet.new(), MapSet.new()}, fn sub, {identities, paths} ->
      identity = {sub.seed_type, sub.seed_name}
      path = {sub.seed_type, sub.name}

      unless profile_name?(sub.name) do
        raise ArgumentError, "invalid profile subscription name: #{inspect(sub.name)}"
      end

      unless Enum.any?(sub.rules, &(&1.key == "system" && &1.op == "eq" && &1.value != "")) do
        raise ArgumentError, "#{sub.name}: profile subscription requires an explicit system rule"
      end

      if MapSet.member?(identities, identity) or MapSet.member?(paths, path) do
        raise ArgumentError, "duplicate #{sub.seed_type} profile subscription: #{sub.name}"
      end

      {MapSet.put(identities, identity), MapSet.put(paths, path)}
    end)

    config
  end

  defp validate_retention!(%__MODULE__{retention: retention} = config)
       when map_size(retention) == 0,
       do: config

  defp validate_retention!(%__MODULE__{} = config) do
    config.subscriptions
    |> Enum.frequencies_by(& &1.name)
    |> Enum.each(fn {name, count} ->
      if count > 1 and Map.has_key?(config.retention, name) do
        raise ArgumentError, "duplicate subscription name with retention: #{name}"
      end
    end)

    limits =
      Enum.reduce(config.subscriptions, %{}, fn sub, limits ->
        case {sub.seed_type, Map.fetch(config.retention, sub.name)} do
          {"nixos", {:ok, count}} ->
            put_retention_limit!(limits, {"nixos", nil}, count)

          {"home-manager", {:ok, count}} ->
            rule = Enum.find(sub.rules, &(&1.key == "username"))
            put_retention_limit!(limits, {"home-manager", get_in(rule.value)}, count)

          _ ->
            limits
        end
      end)

    if count = Map.get(limits, {"home-manager", nil}) do
      Enum.each(limits, fn
        {{"home-manager", _}, other} when other != count ->
          raise ArgumentError, "conflicting retention.keep_generations for home-manager profile"

        _ ->
          :ok
      end)
    end

    config
  end

  defp put_retention_limit!(limits, {type, _} = target, count) do
    Map.update(limits, target, count, fn
      ^count -> count
      _ -> raise ArgumentError, "conflicting retention.keep_generations for #{type} profile"
    end)
  end

  defp parse_subscription_rules(%{"rules" => rules} = sub) when is_list(rules) do
    normalized_rules =
      Enum.map(rules, fn rule ->
        case rule do
          rule when is_binary(rule) ->
            SowerClient.SubscriptionRuleFormat.parse!(rule)

          rule when is_map(rule) ->
            rule
        end
      end)

    Map.put(sub, "rules", normalized_rules)
  end

  defp parse_subscription_rules(sub), do: sub

  defp fill_default_subscription_name(%{"seed_type" => "nixos"} = sub) do
    Map.put(sub, "seed_name", Map.get(sub, "seed_name", default_client_name()))
  end

  defp fill_default_subscription_name(sub), do: sub

  defp process_side_effects(%SowerClient.Config{} = config) do
    # Configure websocket client (only if endpoint is set)
    if config.endpoint do
      uri = URI.parse(config.endpoint)

      uri =
        Map.put(
          uri,
          :path,
          case uri.path do
            nil ->
              "/api/v1"

            p when is_binary(p) ->
              if String.ends_with?(p, "api/v1") do
                p
              else
                p <> "/api/v1"
              end
          end
        )

      Application.put_env(SowerClient.ApiClient, :uri, uri)
    end

    Application.put_env(SowerClient.ApiClient, :token, config.access_token)
    Application.put_env(SowerClient.ApiClient, :reconnect_after_msec, [200, 500, 1_000, 2_000])

    # Expand state_directory path
    %{config | state_directory: Path.expand(config.state_directory)}
  end

  defp override_with_env(%{} = config) do
    sower_envs =
      System.get_env() |> Enum.filter(fn {key, _} -> String.starts_with?(key, "SOWER_") end)

    Enum.reduce(sower_envs, config, &override_env/2)
  end

  defp override_env({"SOWER_ACCESS_TOKEN_FILE", token}, acc) do
    Map.put(acc, "access_token_file", token)
  end

  defp override_env({"SOWER_ACCESS_TOKEN", token}, acc) do
    Map.put(acc, "access_token", token)
  end

  defp override_env({"SOWER_ENDPOINT", token}, acc) do
    Map.put(acc, "endpoint", token)
  end

  defp override_env(_, acc), do: acc
end
