defmodule Sower.CircusServer do
  @moduledoc "Runs a loopback Circus HTTP endpoint for the lifetime of a test."

  def start(handler) do
    opts = [
      plug: fn conn, _ -> handler.(Plug.Conn.fetch_query_params(conn)) end,
      ip: {127, 0, 0, 1},
      port: 0,
      startup_log: false
    ]

    pid = ExUnit.Callbacks.start_supervised!({Bandit, opts}, id: make_ref())
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{port}"
  end
end
