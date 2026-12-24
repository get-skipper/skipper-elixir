defmodule Skipper.SheetsApiRetryTest do
  use ExUnit.Case, async: true

  alias Skipper.SheetsApi.HTTP

  defp run(method, statuses) do
    {:ok, agent} = Agent.start_link(fn -> {statuses, 0} end)

    send = fn ->
      status =
        Agent.get_and_update(agent, fn
          {[s | rest], n} -> {s, {rest, n + 1}}
          {[], n} -> {200, {[], n + 1}}
        end)

      {:ok, {{~c"HTTP/1.1", status, ~c""}, [{~c"retry-after", ~c"3"}], ""}}
    end

    parent = self()

    {:ok, {{_, final, _}, _, _}} =
      HTTP.with_retry(method, send, &Kernel.send(parent, {:slept, &1}))

    {final, Agent.get(agent, &elem(&1, 1))}
  end

  test "retries reads on transient statuses only" do
    assert run(:get, [429, 429]) == {200, 3}
    assert_received {:slept, 3000}
    assert run(:get, [503, 503, 503, 503, 503]) == {503, 4}
    assert run(:get, [403]) == {403, 1}
    assert run(:post, [429]) == {429, 1}
  end

  test "delay honours Retry-After, else backs off" do
    assert HTTP.retry_delay(0, ~c"3600") == 60_000
    assert HTTP.retry_delay(2, ~c"soon") in 2000..3999
  end
end
