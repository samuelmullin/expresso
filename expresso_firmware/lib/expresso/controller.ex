defmodule ExpressoFirmware.Controller do
  use GenServer

  require Logger
  alias Circuits.GPIO
  alias ExpressoFirmware.Config

  @moduledoc """
  PID goes brrr
  """

  @brew_switch_pin Application.compile_env!(:expresso_firmware, :brew_switch_pin)
  @steam_switch_pin Application.compile_env!(:expresso_firmware, :steam_switch_pin)

  # Lambda Tuning parameters
  @default_tau_seconds 45.0
  @default_lambda_seconds 10.0
  @default_steam_lambda_seconds 15.0
  @default_process_gain 1.0
  @history_max 600

  # Anti-windup: max fraction of output the integral term may ever contribute.
  # error_sum's clamp is derived from this and the *current* ki (rather than a
  # flat error_sum limit) so integral authority stays consistent regardless of
  # what ki autotune computes — a fixed error_sum clamp sized for one ki value
  # silently strangles integral action under a much smaller autotuned ki.
  @max_integral_output_pct 50.0

  # Sensor safety bounds (DS18B20 range is -55°C to +125°C; boiler can't physically exceed these)
  @sensor_min_c 0.0
  @sensor_max_c 200.0
  @sensor_failure_threshold 3

  # Max continuous brew time before forced heater cut
  @max_brew_ms 60_000

  # Mechanical switch contact bounce: without this, a single physical
  # actuation can fire the GPIO interrupt dozens of times within
  # milliseconds (observed on hardware: 20+ ON/OFF events inside 30ms),
  # each one resetting error_sum and swapping gains/setpoint.
  @switch_debounce_ms 50

  # Step-response calibration defaults
  @cal_step_output 50        # % heater output during step
  @cal_duration_ms 300_000   # 5 minutes
  @cal_max_start_temp 40.0   # require cold machine

  # Keys that are safe to persist to / load from the config file.
  # Runtime-only State fields (mode, initialized, brew_switch_state, error_sum, etc.) are excluded.
  @persisted_keys [
    :autotune_enabled, :brew_kp, :brew_ki, :brew_kd, :lambda_seconds,
    :tau_seconds, :process_gain, :brew_setpoint, :steam_setpoint,
    :brew_cooling_compensation_c, :brew_kp_multiplier,
    :steam_cooling_compensation_c, :steam_kp_multiplier,
    :steam_kp, :steam_ki, :steam_kd, :steam_lambda_seconds, :cycle_ms,
    :calibrated
  ]

  # Gain fields owned by the autotune system. When autotune is enabled, set_config
  # rejects changes to these — they are controlled exclusively by autotune_lambda.
  @autotune_managed_keys [:kp, :ki, :kd, :brew_kp, :brew_ki, :brew_kd, :steam_kp, :steam_ki, :steam_kd]

  defmodule State do
    defstruct kp: 16.0,
              ki: 2.5,
              kd: 16.0,
              # Brew-mode gain anchors (source of truth; active kp/ki/kd is set from these)
              brew_kp: 16.0,
              brew_ki: 2.5,
              brew_kd: 16.0,
              # Steam-mode gains
              steam_kp: 0.75,
              steam_ki: 0.0125,
              steam_kd: 0.0,
              steam_lambda_seconds: 15.0,
              # Lambda Tuning parameters
              tau_seconds: 45.0,
              process_gain: 1.0,
              lambda_seconds: 10.0,
              # Brew phase feedforward (moved from module attributes)
              brew_cooling_compensation_c: 2.7,
              brew_kp_multiplier: 3.0,
              # Steam phase feedforward when water is flowing (brew switch on
              # while steaming)
              steam_cooling_compensation_c: 2.7,
              steam_kp_multiplier: 3.0,
              # Autotune toggle
              autotune_enabled: true,
              cycle_ms: 1000,
              reporting_interval_ms: 100,
              setpoint: 101.0,
              brew_setpoint: 101.0,
              steam_setpoint: 155.0,
              max_integral: 20.0,
              min_output: 0,
              max_output: 100,
              brew_pwm_output: 30.0,
              brew_switch_ref: nil,
              steam_switch_ref: nil,
              brew_switch_state: :off,
              steam_switch_state: :off,
              brew_switch_changed_ms: nil,
              steam_switch_changed_ms: nil,
              mode: :disabled,
              reading: 20.0,
              last_error: 0,
              last_output: 0,
              error_sum: 0.0,
              initialized: false,
              history: :queue.new(),
              history_count: 0,
              sensor_failure_count: 0,
              brew_start_ms: nil,
              disable_reason: nil,
              cal_start_temp: nil,
              cal_start_ms: nil,
              cal_samples: [],
              calibrated: false
  end

  # --- Public API ---

  def child_spec(config) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [config]},
      restart: :permanent,
      shutdown: 5_000,
      type: :worker
    }
  end

  def start_link(config \\ []) do
    GenServer.start_link(__MODULE__, config, name: __MODULE__)
  end

  def set_config(new_config), do: GenServer.call(__MODULE__, {:set_config, new_config})
  def get_state(), do: GenServer.call(__MODULE__, :get_state)
  def get_history(), do: GenServer.call(__MODULE__, :get_history)
  def enable_pid(), do: GenServer.cast(__MODULE__, :enable_pid)
  def disable_pid(), do: GenServer.cast(__MODULE__, :disable_pid)

  @doc """
  Calculate PID gains using Lambda Tuning method.
  """
  def calculate_lambda_gains(
        tau_seconds \\ @default_tau_seconds,
        lambda_seconds \\ @default_lambda_seconds,
        process_gain \\ @default_process_gain
      ) do
    kp = 1 / process_gain * (tau_seconds / (lambda_seconds + tau_seconds))
    ki = kp / (tau_seconds + lambda_seconds)
    kd = 0

    {kp, ki, kd}
  end

  def autotune_lambda(lambda_seconds) do
    GenServer.call(__MODULE__, {:autotune_lambda, lambda_seconds})
  end

  @doc """
  Start a step-response calibration to measure tau and process_gain.
  Requires temperature < #{@cal_max_start_temp}°C. Applies #{@cal_step_output}%
  heater output for #{div(@cal_duration_ms, 60_000)} minutes, then fits a
  first-order model and saves the results.
  """
  def start_calibration do
    GenServer.call(__MODULE__, :start_calibration, @cal_duration_ms + 10_000)
  end

  @impl true
  def init(config) do
    {:ok, brew_switch_ref} = GPIO.open(@brew_switch_pin, :input, pull_mode: :pullup)
    Circuits.GPIO.set_interrupts(brew_switch_ref, :both)
    {:ok, steam_switch_ref} = GPIO.open(@steam_switch_pin, :input, pull_mode: :pullup)
    Circuits.GPIO.set_interrupts(steam_switch_ref, :both)

    # File config wins over passed-in config for user-facing settings.
    # Only allowed persisted keys are merged to prevent hand-edited runtime fields
    # (e.g. mode: :pid) from taking effect on boot.
    file_config =
      case Config.load() do
        {:ok, map} -> map |> Map.to_list() |> Keyword.new() |> Keyword.take(@persisted_keys)
        _ -> []
      end

    merged = Keyword.merge(config, file_config)

    autotune_enabled = Keyword.get(merged, :autotune_enabled, true)
    tau = Keyword.get(merged, :tau_seconds, @default_tau_seconds)
    lambda = Keyword.get(merged, :lambda_seconds, @default_lambda_seconds)
    steam_lambda = Keyword.get(merged, :steam_lambda_seconds, @default_steam_lambda_seconds)
    raw_gain = Keyword.get(merged, :process_gain, @default_process_gain)
    # process_gain: 0 causes 1/0 ArithmeticError in calculate_lambda_gains, crashing init
    # after GPIO refs are opened but before {:ok, state} is returned — leaking both pins.
    process_gain = if raw_gain > 0, do: raw_gain, else: (Logger.error("Config process_gain=#{raw_gain} is invalid, using default #{@default_process_gain}"); @default_process_gain)

    merged =
      if autotune_enabled do
        {brew_kp, brew_ki, brew_kd} = calculate_lambda_gains(tau, lambda, process_gain)
        {steam_kp, steam_ki, steam_kd} = calculate_lambda_gains(tau, steam_lambda, process_gain)

        Logger.info(
          "Controller init: autotune=on " <>
            "brew_kp=#{Float.round(brew_kp, 3)}, steam_kp=#{Float.round(steam_kp, 3)}, " <>
            "brew_setpoint=#{Keyword.get(merged, :brew_setpoint, 101.0)}°C"
        )

        merged
        |> Keyword.put(:brew_kp, brew_kp)
        |> Keyword.put(:brew_ki, brew_ki)
        |> Keyword.put(:brew_kd, brew_kd)
        |> Keyword.put(:steam_kp, steam_kp)
        |> Keyword.put(:steam_ki, steam_ki)
        |> Keyword.put(:steam_kd, steam_kd)
        # Active gains start as brew gains (not in steam or brew-boost mode at boot)
        |> Keyword.put(:kp, brew_kp)
        |> Keyword.put(:ki, brew_ki)
        |> Keyword.put(:kd, brew_kd)
      else
        brew_kp = Keyword.get(merged, :brew_kp, 16.0)
        brew_ki = Keyword.get(merged, :brew_ki, 2.5)
        brew_kd = Keyword.get(merged, :brew_kd, 16.0)

        Logger.info(
          "Controller init: autotune=off " <>
            "brew_kp=#{Float.round(brew_kp, 3)}, " <>
            "brew_setpoint=#{Keyword.get(merged, :brew_setpoint, 101.0)}°C"
        )

        # Active gains = brew gains
        merged
        |> Keyword.put(:kp, brew_kp)
        |> Keyword.put(:ki, brew_ki)
        |> Keyword.put(:kd, brew_kd)
      end

    Process.send_after(self(), :control_loop, 1000)

    initial_reading =
      try do
        get_reading()
      catch
        :exit, _ -> nil
        _, _ -> nil
      end

    sensor_ok = valid_reading?(initial_reading)
    reading = if sensor_ok, do: initial_reading, else: 20.0

    base_state =
      struct(State, merged ++ [brew_switch_ref: brew_switch_ref, steam_switch_ref: steam_switch_ref, reading: reading])

    state =
      if not base_state.calibrated and sensor_ok and initial_reading < @cal_max_start_temp do
        Logger.info("First run: no calibration on file — auto-starting step-response calibration")
        begin_calibration(base_state)
      else
        if not base_state.calibrated do
          if sensor_ok do
            Logger.warning("Not calibrated and machine is warm (#{reading}°C) — using default gains until next cold boot")
          else
            Logger.warning("Not calibrated and initial sensor reading was unavailable — using default gains until next cold boot")
          end

          struct(base_state, disable_reason: :calibration_needed)
        else
          # Already calibrated — resume active control on every restart (OTA
          # reboot, crash recovery, power cycle) instead of coming up
          # :disabled and requiring a manual Enable click or brew-switch
          # cycle every single time.
          Logger.info("Calibrated — resuming PID control on boot")
          struct(base_state, mode: :pid, initialized: false)
        end
      end

    {:ok, state}
  end

  # --- Callbacks ---
  @impl true
  def handle_call(:get_state, _from, state), do: {:reply, state, state}

  @impl true
  def handle_call(:get_history, _from, state), do: {:reply, :queue.to_list(state.history), state}

  @impl true
  def handle_call({:set_config, new_config}, _, %State{} = state) do
    # Normalize map input to keyword list so downstream Keyword functions work correctly
    new_config = if is_map(new_config), do: Map.to_list(new_config), else: new_config

    # Determine effective autotune state for this call — the incoming config may be
    # enabling or disabling autotune, so we must use that value, not the old state.
    effective_autotune = Keyword.get(new_config, :autotune_enabled, state.autotune_enabled)

    # When autotune is enabled (now or after this call), reject attempts to set gain fields it owns
    new_config =
      if effective_autotune do
        {blocked, allowed} = Enum.split_with(new_config, fn {k, _} -> k in @autotune_managed_keys end)

        if blocked != [] do
          Logger.warning(
            "set_config: ignoring #{inspect(Enum.map(blocked, &elem(&1, 0)))} — managed by autotune. " <>
              "Disable autotune or call autotune_lambda/1 to update gains."
          )
        end

        allowed
      else
        new_config
      end

    # Keep brew anchor fields in sync when active gains are updated manually
    synced =
      new_config
      |> then(fn cfg ->
        if kp = cfg[:kp], do: Keyword.put_new(cfg, :brew_kp, kp), else: cfg
      end)
      |> then(fn cfg ->
        if ki = cfg[:ki], do: Keyword.put_new(cfg, :brew_ki, ki), else: cfg
      end)
      |> then(fn cfg ->
        if kd = cfg[:kd], do: Keyword.put_new(cfg, :brew_kd, kd), else: cfg
      end)

    new_state = struct(state, synced)

    # Persist the updated config (log failure but don't crash)
    save_map =
      @persisted_keys
      |> Enum.filter(&Keyword.has_key?(synced, &1))
      |> Enum.into(%{}, fn k -> {k, Map.get(new_state, k)} end)

    unless map_size(save_map) == 0 do
      case Config.save(save_map) do
        :ok -> :ok
        {:error, reason} -> Logger.error("Config.save failed: #{inspect(reason)}")
      end
    end

    {:reply, new_state, new_state}
  end

  @impl true
  def handle_call({:autotune_lambda, _lambda_seconds}, _from, %State{autotune_enabled: false} = state) do
    {:reply, {:error, :autotune_disabled}, state}
  end

  @impl true
  def handle_call({:autotune_lambda, lambda_seconds}, _from, state) do
    {new_brew_kp, new_brew_ki, new_brew_kd} =
      calculate_lambda_gains(state.tau_seconds, lambda_seconds, state.process_gain)

    {new_steam_kp, new_steam_ki, new_steam_kd} =
      calculate_lambda_gains(state.tau_seconds, state.steam_lambda_seconds, state.process_gain)

    # Apply to active gains based on which mode we're in.
    # Flow-compensation Kp multipliers must be preserved if water is flowing.
    {active_kp, active_ki, active_kd} =
      cond do
        state.steam_switch_state == :on and state.brew_switch_state == :on ->
          {new_steam_kp * state.steam_kp_multiplier, new_steam_ki, new_steam_kd}
        state.steam_switch_state == :on ->
          {new_steam_kp, new_steam_ki, new_steam_kd}
        state.brew_switch_state == :on ->
          {new_brew_kp * state.brew_kp_multiplier, new_brew_ki, new_brew_kd}
        true ->
          {new_brew_kp, new_brew_ki, new_brew_kd}
      end

    Logger.info(
      "Re-tuning with lambda=#{lambda_seconds}s: " <>
        "brew_kp=#{Float.round(new_brew_kp, 3)}, steam_kp=#{Float.round(new_steam_kp, 3)}"
    )

    new_state =
      struct(state,
        kp: active_kp,
        ki: active_ki,
        kd: active_kd,
        brew_kp: new_brew_kp,
        brew_ki: new_brew_ki,
        brew_kd: new_brew_kd,
        steam_kp: new_steam_kp,
        steam_ki: new_steam_ki,
        steam_kd: new_steam_kd,
        lambda_seconds: lambda_seconds
      )

    Config.save(%{
      brew_kp: new_brew_kp,
      brew_ki: new_brew_ki,
      brew_kd: new_brew_kd,
      steam_kp: new_steam_kp,
      steam_ki: new_steam_ki,
      steam_kd: new_steam_kd,
      lambda_seconds: lambda_seconds
    })
    |> case do
      :ok -> :ok
      {:error, reason} -> Logger.error("Config.save after autotune failed: #{inspect(reason)}")
    end

    {:reply, {:ok, {new_brew_kp, new_brew_ki, new_brew_kd}}, new_state}
  end

  @impl true
  def handle_call(:start_calibration, _from, %State{mode: :calibrating} = state) do
    {:reply, {:error, :already_calibrating}, state}
  end

  @impl true
  def handle_call(:start_calibration, _from, state) do
    if state.reading > @cal_max_start_temp do
      {:reply, {:error, :temperature_too_high}, state}
    else
      new_state = begin_calibration(state)
      Process.send_after(self(), :control_loop, state.cycle_ms)
      {:reply, :ok, new_state, 2 * state.cycle_ms}
    end
  end

  @impl true
  def handle_cast(:enable_pid, %State{} = state) do
    Logger.info("Enabling PID")

    base = struct(state, disable_reason: nil)

    case {state.steam_switch_state, state.brew_switch_state} do
      {:on, :on} ->
        {:noreply, steam_flow_pid_state(base)}

      {:on, :off} ->
        {:noreply,
         struct(base,
           mode: :pid,
           initialized: false,
           setpoint: state.steam_setpoint,
           kp: state.steam_kp,
           ki: state.steam_ki,
           kd: state.steam_kd
         )}

      {:off, :on} ->
        {:noreply, brew_pid_state(base)}

      {:off, :off} ->
        {:noreply, struct(base, mode: :pid, initialized: false)}
    end
  end

  @impl true
  def handle_cast(:disable_pid, %State{} = state) do
    Logger.info("Disabling PID")
    heater().set_output(0, state.max_output)

    {:noreply, struct(state, mode: :disabled)}
  end

  @impl true
  def handle_info({:circuits_gpio, @brew_switch_pin, _timestamp, 1}, %State{brew_switch_state: :off} = state) do
    {:noreply, state}
  end

  @impl true
  def handle_info({:circuits_gpio, @brew_switch_pin, _timestamp, 1}, state) do
    if debounced?(state.brew_switch_changed_ms) do
      {:noreply, state}
    else
      now = System.monotonic_time(:millisecond)

      if state.steam_switch_state == :on do
        # Steam takes precedence: water is no longer flowing, so drop the
        # steam-flow feedforward and return to baseline steam gains/setpoint.
        Logger.info(
          "Brew switch OFF while steaming — ending steam flow compensation, restoring setpoint #{state.steam_setpoint}°C"
        )

        {:noreply,
         struct(state,
           brew_switch_state: :off,
           brew_switch_changed_ms: now,
           brew_start_ms: nil,
           setpoint: state.steam_setpoint,
           kp: state.steam_kp,
           ki: state.steam_ki,
           kd: state.steam_kd,
           error_sum: 0.0,
           last_error: 0,
           initialized: false
         )}
      else
        Logger.info(
          "Brew switch OFF - returning to normal PID. " <>
            "Restore setpoint to #{state.brew_setpoint}°C and gains to brew baseline"
        )

        normal_state =
          struct(state,
            brew_switch_state: :off,
            brew_switch_changed_ms: now,
            mode: :pid,
            initialized: false,
            setpoint: state.brew_setpoint,
            kp: state.brew_kp,
            ki: state.brew_ki,
            kd: state.brew_kd,
            error_sum: 0.0,
            last_error: 0,
            brew_start_ms: nil,
            disable_reason: nil
          )

        {:noreply, normal_state}
      end
    end
  end

  @impl true
  def handle_info({:circuits_gpio, @brew_switch_pin, _timestamp, 0}, %State{brew_switch_state: :on} = state) do
    {:noreply, state}
  end

  @impl true
  def handle_info({:circuits_gpio, @brew_switch_pin, _timestamp, 0}, state) do
    if debounced?(state.brew_switch_changed_ms) do
      {:noreply, state}
    else
      now = System.monotonic_time(:millisecond)

      if state.steam_switch_state == :on do
        Logger.info(
          "Brew switch ON while steaming - activating steam flow compensation. " <>
            "Boost setpoint by #{state.steam_cooling_compensation_c}°C and Kp by #{state.steam_kp_multiplier}×"
        )

        new_state =
          steam_flow_pid_state(
            struct(state,
              brew_switch_state: :on,
              brew_switch_changed_ms: now,
              brew_start_ms: nil
            )
          )

        # React to the cold-water refill immediately rather than waiting for
        # the pending control loop timer.
        send(self(), :control_loop)

        {:noreply, new_state}
      else
        Logger.info(
          "Brew switch ON - activating PID with feedforward compensation. " <>
            "Boost setpoint by #{state.brew_cooling_compensation_c}°C and Kp by #{state.brew_kp_multiplier}×"
        )

        new_state =
          brew_pid_state(
            struct(state,
              brew_start_ms: now,
              brew_switch_changed_ms: now
            )
          )

        # Don't wait for whatever :control_loop timer happens to already be
        # pending (up to cycle_ms away) — react to the disturbance now.
        send(self(), :control_loop)

        {:noreply, new_state}
      end
    end
  end

  @impl true
  def handle_info({:circuits_gpio, @steam_switch_pin, _timestamp, 1}, %State{steam_switch_state: :off} = state) do
    {:noreply, state}
  end

  @impl true
  def handle_info({:circuits_gpio, @steam_switch_pin, _timestamp, 1}, state) do
    if debounced?(state.steam_switch_changed_ms) do
      {:noreply, state}
    else
      now = System.monotonic_time(:millisecond)

      if state.brew_switch_state == :on do
        Logger.info(
          "Steam switch OFF while brew switch is on - switching to brew gains and boosted setpoint"
        )

        {:noreply,
         brew_pid_state(
           struct(state,
             steam_switch_state: :off,
             steam_switch_changed_ms: now,
             brew_start_ms: now,
             error_sum: 0.0,
             last_error: 0
           )
         )}
      else
        Logger.info("Steam switch OFF - restoring brew gains and setpoint #{state.brew_setpoint}°C")

        {:noreply,
         struct(state,
           steam_switch_state: :off,
           steam_switch_changed_ms: now,
           setpoint: state.brew_setpoint,
           kp: state.brew_kp,
           ki: state.brew_ki,
           kd: state.brew_kd,
           error_sum: 0.0,
           last_error: 0,
           initialized: false
         )}
      end
    end
  end

  @impl true
  def handle_info({:circuits_gpio, @steam_switch_pin, _timestamp, 0}, %State{steam_switch_state: :on} = state) do
    {:noreply, state}
  end

  @impl true
  def handle_info({:circuits_gpio, @steam_switch_pin, _timestamp, 0}, state) do
    if debounced?(state.steam_switch_changed_ms) do
      {:noreply, state}
    else
      now = System.monotonic_time(:millisecond)

      if state.brew_switch_state == :on do
        Logger.info(
          "Steam switch ON with brew switch on - activating steam flow compensation. " <>
            "Boost setpoint by #{state.steam_cooling_compensation_c}°C and Kp by #{state.steam_kp_multiplier}×"
        )

        new_state =
          steam_flow_pid_state(
            struct(state,
              steam_switch_state: :on,
              steam_switch_changed_ms: now,
              brew_start_ms: nil
            )
          )

        send(self(), :control_loop)
        {:noreply, new_state}
      else
        Logger.info("Steam switch ON - switching to steam gains and setpoint #{state.steam_setpoint}°C")

        {:noreply,
         struct(state,
           steam_switch_state: :on,
           steam_switch_changed_ms: now,
           setpoint: state.steam_setpoint,
           kp: state.steam_kp,
           ki: state.steam_ki,
           kd: state.steam_kd,
           error_sum: 0.0,
           last_error: 0,
           # Steam supersedes any in-progress brew; the brew timeout must not fire
           # while the steam switch is on.
           brew_start_ms: nil,
           initialized: false
         )}
      end
    end
  end

  @impl true
  def handle_info({:circuits_gpio, pin, _timestamp, value}, state) do
    Logger.info("That pin was unexpected!  Pin: #{pin} value: #{value}")
    {:noreply, state}
  end

  @impl true
  def handle_info(:timeout, state) do
    Logger.error("Watchdog: control loop stalled — forcing restart")
    {:stop, :watchdog_timeout, state}
  end

  @impl true
  def handle_info(:control_loop, %State{} = state) do
    # Interrupts can be lost to bounce filtering or missed entirely (e.g. a
    # switch already on at boot). Reconcile against the actual GPIO levels on
    # every cycle so the controller can never stay stuck in the wrong mode.
    state
    |> sync_switch_states()
    |> do_control_loop()
  end

  @impl true
  def handle_info(message, state) do
    Logger.info(
      "Unxpected info message received!  Killing PID output.  Message: #{inspect(message)} State: #{inspect(state)}"
    )

    heater().set_output(0, state.max_output)
    {:noreply, state}
  end

  defp do_control_loop(%State{mode: :pid, initialized: false} = state) do
    reading = get_reading()

    if valid_reading?(reading) do
      Logger.debug("PID controller initializing: setpoint=#{state.setpoint}, reading=#{reading}")
      state = struct(state, reading: reading, last_error: state.setpoint - reading, initialized: true, sensor_failure_count: 0)
      state = record_sample(state, reading, state.last_output)
      Process.send_after(self(), :control_loop, state.cycle_ms)
      {:noreply, state, 2 * state.cycle_ms}
    else
      state = handle_sensor_failure(state)
      Process.send_after(self(), :control_loop, state.cycle_ms)
      {:noreply, state, 2 * state.cycle_ms}
    end
  end

  defp do_control_loop(%State{mode: :pid, initialized: true} = state) do
    state = maybe_timeout_brew(state)

    if state.mode == :disabled do
      Process.send_after(self(), :control_loop, state.cycle_ms)
      {:noreply, state, 2 * state.cycle_ms}
    else
      reading = get_reading()

      if valid_reading?(reading) do
        state = struct(state, sensor_failure_count: 0)
        error = state.setpoint - reading
        error_change = error - state.last_error

        unclamped_output = state.kp * error + state.ki * state.error_sum + state.kd * error_change

        error_sum =
          if unclamped_output >= state.max_output or unclamped_output <= state.min_output do
            state.error_sum
          else
            clamp_integral(state.error_sum + error, effective_max_integral(state.ki))
          end

        output =
          unclamped_output
          |> floor()
          |> clamp_output(state.min_output, state.max_output)

        state = struct(state, error_sum: error_sum, last_output: output, last_error: error, reading: reading)
        heater().set_output(output, state.max_output)
        state = record_sample(state, reading, output)
        Process.send_after(self(), :control_loop, state.cycle_ms)
        {:noreply, state, 2 * state.cycle_ms}
      else
        state = handle_sensor_failure(state)
        Process.send_after(self(), :control_loop, state.cycle_ms)
        {:noreply, state, 2 * state.cycle_ms}
      end
    end
  end

  defp do_control_loop(%State{mode: :pwm} = state) do
    Logger.warning(
      "PWM mode is deprecated. Brew phase now uses intelligent PID with feedforward. " <>
        "Treating as :pid mode."
    )

    # Delegate to PID mode handler (will handle the next control loop)
    do_control_loop(struct(state, mode: :pid, initialized: false))
  end

  defp do_control_loop(%State{mode: :calibrating} = state) do
    reading = get_reading()
    elapsed = System.monotonic_time(:millisecond) - state.cal_start_ms

    heater().set_output(@cal_step_output, state.max_output)
    state = record_sample(state, reading, @cal_step_output)

    if elapsed >= @cal_duration_ms do
      # Fit uses only historically collected samples — not the final trigger reading
      # which arrives at an imprecise elapsed time and may be stale.
      case fit_step_response(state.cal_start_temp, state.cal_samples) do
        {:ok, tau, process_gain} ->
          Logger.info(
            "Calibration complete: tau=#{Float.round(tau, 1)}s, process_gain=#{Float.round(process_gain, 3)}"
          )
          heater().set_output(0, state.max_output)
          {new_brew_kp, new_brew_ki, new_brew_kd} = calculate_lambda_gains(tau, state.lambda_seconds, process_gain)
          {new_steam_kp, new_steam_ki, new_steam_kd} = calculate_lambda_gains(tau, state.steam_lambda_seconds, process_gain)
          calibrated =
            case Config.save(%{
              tau_seconds: tau,
              process_gain: process_gain,
              brew_kp: new_brew_kp, brew_ki: new_brew_ki, brew_kd: new_brew_kd,
              steam_kp: new_steam_kp, steam_ki: new_steam_ki, steam_kd: new_steam_kd,
              calibrated: true
            }) do
              :ok -> true
              {:error, reason} ->
                Logger.error("Config.save after calibration failed: #{inspect(reason)} — will re-calibrate on next cold boot")
                false
            end
          # On success, hand straight back to PID control — calibrating and then
          # sitting at 0% output forever isn't useful. A failed save leaves the
          # machine :disabled since it genuinely needs attention (it'll
          # re-calibrate on the next cold boot).
          {active_kp, active_ki, active_kd} =
            cond do
              state.steam_switch_state == :on and state.brew_switch_state == :on ->
                {new_steam_kp * state.steam_kp_multiplier, new_steam_ki, new_steam_kd}

              state.steam_switch_state == :on ->
                {new_steam_kp, new_steam_ki, new_steam_kd}

              true ->
                {new_brew_kp, new_brew_ki, new_brew_kd}
            end

          new_state =
            struct(state,
              mode: if(calibrated, do: :pid, else: :disabled),
              initialized: false,
              tau_seconds: tau,
              process_gain: process_gain,
              brew_kp: new_brew_kp, brew_ki: new_brew_ki, brew_kd: new_brew_kd,
              steam_kp: new_steam_kp, steam_ki: new_steam_ki, steam_kd: new_steam_kd,
              kp: active_kp, ki: active_ki, kd: active_kd,
              cal_samples: [],
              calibrated: calibrated,
              disable_reason: if(calibrated, do: nil, else: :calibration_needed)
            )
          Process.send_after(self(), :control_loop, state.cycle_ms)
          {:noreply, struct(new_state, reading: reading), 2 * state.cycle_ms}

        {:error, reason} ->
          Logger.error("Calibration failed: #{inspect(reason)}")
          heater().set_output(0, state.max_output)
          Process.send_after(self(), :control_loop, state.cycle_ms)
          {:noreply, struct(state, mode: :disabled, cal_samples: [], reading: reading, disable_reason: :calibration_needed), 2 * state.cycle_ms}
      end
    else
      samples =
        if valid_reading?(reading) do
          [{elapsed, reading} | state.cal_samples]
        else
          Logger.warning("Calibration: invalid reading at #{div(elapsed, 1000)}s — skipping sample")
          state.cal_samples
        end
      Process.send_after(self(), :control_loop, state.cycle_ms)
      {:noreply, struct(state, cal_samples: samples, reading: reading), 2 * state.cycle_ms}
    end
  end

  defp do_control_loop(%State{mode: :disabled} = state) do
    Logger.debug("Heater control is disabled")

    reading = get_reading()
    reading = if valid_reading?(reading), do: reading, else: state.reading

    state = struct(state, reading: reading, last_output: 0, last_error: 0, error_sum: 0)
    state = record_sample(state, reading, 0)

    Process.send_after(self(), :control_loop, state.cycle_ms)
    {:noreply, state, 2 * state.cycle_ms}
  end

  @impl true
  def terminate(reason, %State{} = state) do
    Logger.error("Controller terminating; forcing heater off. Reason: #{inspect(reason)}")
    shutdown_heater(state)
    :ok
  end

  # --- Private API ---

  # Fit a first-order step-response model from calibration samples.
  # Assumes the run is long enough that the final temperature approximates T_ss
  # (5 min / expected tau_max ~120s → ~2.5 time constants → 91%+ rise).
  # samples: [{elapsed_ms, temp}, ...]
  # Returns {:ok, tau_seconds, process_gain} or {:error, reason}
  defp fit_step_response(t_start, samples) do
    ordered = Enum.sort_by(samples, fn {t, _} -> t end)
    {t_end_ms, t_end} = List.last(ordered)

    delta_ss = t_end - t_start

    if delta_ss < 5.0 do
      {:error, :insufficient_temperature_rise}
    else
      # Tau: find when temp first crosses 63.2% of the observed rise (T_end ≈ T_ss)
      target = t_start + 0.632 * delta_ss

      tau_ms =
        case Enum.find(ordered, fn {_, temp} -> temp >= target end) do
          nil -> t_end_ms
          {t, _} -> t
        end

      tau_s = max(tau_ms / 1000.0, 1.0)
      process_gain = delta_ss / @cal_step_output

      {:ok, tau_s, process_gain}
    end
  end

  defp begin_calibration(state) do
    Logger.info("Starting step-response calibration: T_start=#{state.reading}°C, step=#{@cal_step_output}%")
    heater().set_output(@cal_step_output, state.max_output)
    struct(state,
      mode: :calibrating,
      cal_start_temp: state.reading,
      cal_start_ms: System.monotonic_time(:millisecond),
      cal_samples: [{0, state.reading}],
      disable_reason: nil
    )
  end

  defp sync_switch_states(state) do
    state = sync_switch(state, :brew, @brew_switch_pin, state.brew_switch_ref, state.brew_switch_state)
    sync_switch(state, :steam, @steam_switch_pin, state.steam_switch_ref, state.steam_switch_state)
  end

  defp sync_switch(state, _name, _pin, nil, _current), do: state

  defp sync_switch(state, name, pin, ref, current) do
    case read_gpio(ref) do
      raw when raw in [0, 1] ->
        desired = if raw == 0, do: :on, else: :off

        if desired != current do
          Logger.warning(
            "Reconciling #{name} switch: GPIO=#{raw} indicates #{desired}, state was #{current}"
          )

          {:noreply, new_state} = handle_info({:circuits_gpio, pin, 0, raw}, state)
          new_state
        else
          state
        end

      _ ->
        state
    end
  end

  defp read_gpio(ref) do
    GPIO.read(ref)
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  defp valid_reading?(r), do: is_number(r) and r >= @sensor_min_c and r <= @sensor_max_c

  defp debounced?(nil), do: false

  defp debounced?(last_change_ms) do
    System.monotonic_time(:millisecond) - last_change_ms < @switch_debounce_ms
  end

  defp handle_sensor_failure(state) do
    count = state.sensor_failure_count + 1
    Logger.warning("Sensor reading out of range (#{count}/#{@sensor_failure_threshold})")

    if count >= @sensor_failure_threshold do
      Logger.error("Sensor failure — disabling heater")
      heater().set_output(0, state.max_output)
      struct(state, sensor_failure_count: count, mode: :disabled, disable_reason: :sensor_failure)
    else
      struct(state, sensor_failure_count: count)
    end
  end

  defp maybe_timeout_brew(%State{brew_switch_state: :on, steam_switch_state: :off, brew_start_ms: t0} = state)
       when not is_nil(t0) do
    elapsed = System.monotonic_time(:millisecond) - t0

    if elapsed >= @max_brew_ms do
      Logger.warning("Brew timeout (#{div(elapsed, 1000)}s) — disabling heater")
      heater().set_output(0, state.max_output)
      struct(state, mode: :disabled, brew_start_ms: nil, disable_reason: :brew_timeout)
    else
      state
    end
  end

  defp maybe_timeout_brew(state), do: state

  # Our output is the % of the Duty Cycle that the Heater should run.  A value of 25.0 will run
  # the heater for 25% of the configured duty cycle.  The max and min output values are configurable.
  defp clamp_output(output, min_output, _max_output) when output < min_output, do: 0
  defp clamp_output(output, _min_output, max_output) when output > max_output, do: max_output
  defp clamp_output(output, _, _), do: output

  # Clamp the integral to prevent integral windup
  defp clamp_integral(integral, max_integral) when integral > max_integral, do: max_integral
  defp clamp_integral(integral, max_integral) when integral < -max_integral, do: -max_integral
  defp clamp_integral(integral, _), do: integral

  # ki <= 0 contributes nothing to output regardless of error_sum, so the
  # clamp value is moot — 0.0 keeps error_sum from growing unboundedly.
  defp effective_max_integral(ki) when ki > 0, do: @max_integral_output_pct / ki
  defp effective_max_integral(_ki), do: 0.0

  defp get_reading(), do: heater().get_reading()

  defp record_sample(state, reading, output) do
    sample = %{
      t: System.os_time(:millisecond),
      temp: reading,
      sp: state.setpoint,
      out: output,
      mode: state.mode
    }

    {q, count} =
      if state.history_count >= @history_max do
        {{:value, _oldest}, new_q} = :queue.out(state.history)
        {new_q, state.history_count}
      else
        {state.history, state.history_count + 1}
      end

    struct(state, history: :queue.in(sample, q), history_count: count)
  end

  defp brew_pid_state(state) do
    new_setpoint = state.brew_setpoint + state.brew_cooling_compensation_c

    struct(state,
      brew_switch_state: :on,
      mode: :pid,
      # Compute output on the very next tick instead of freezing output for a
      # full cycle_ms to re-baseline first. That freeze exists to avoid a
      # derivative kick from the setpoint jump, but Lambda-tuned gains always
      # have kd: 0 (see calculate_lambda_gains/3), so there's nothing to
      # protect against — it was pure dead time right when the boiler needs
      # to respond fastest to the brew disturbance.
      initialized: true,
      setpoint: new_setpoint,
      kp: state.brew_kp * state.brew_kp_multiplier,
      ki: state.brew_ki,
      kd: state.brew_kd,
      error_sum: 0.0,
      last_error: new_setpoint - state.reading
    )
  end

  defp steam_flow_pid_state(state) do
    new_setpoint = state.steam_setpoint + state.steam_cooling_compensation_c

    struct(state,
      steam_switch_state: :on,
      mode: :pid,
      # Same reasoning as brew_pid_state/1: react on the next tick rather than
      # freezing heater output for a whole cycle while cold water is refilling
      # the boiler.
      initialized: true,
      setpoint: new_setpoint,
      kp: state.steam_kp * state.steam_kp_multiplier,
      ki: state.steam_ki,
      kd: state.steam_kd,
      error_sum: 0.0,
      last_error: new_setpoint - state.reading,
      brew_start_ms: nil
    )
  end

  defp shutdown_heater(state) do
    heater().set_output(0, state.max_output)
    :ok
  rescue
    error ->
      Logger.error("Controller heater shutdown raised: #{inspect(error)}")
      :error
  catch
    kind, reason ->
      Logger.error("Controller heater shutdown failed: #{inspect({kind, reason})}")
      :error
  end

  defp heater(),
    do: Application.get_env(:expresso_firmware, :heater_module, ExpressoFirmware.StubHeater)
end
