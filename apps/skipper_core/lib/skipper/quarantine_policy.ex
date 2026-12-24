defmodule Skipper.QuarantinePolicy do
  @moduledoc "`SKIPPER_STALE_DAYS` and `SKIPPER_MAX_QUARANTINE_DAYS`."

  alias Skipper.Log

  @doc "A positive whole number from the environment, or nil when unset or invalid."
  def days_from_env(name) do
    raw = System.get_env(name, "")

    case Integer.parse(raw) do
      {days, ""} when days > 0 ->
        days

      _ ->
        if raw != "",
          do: Log.alert("#{name} must be a positive whole number; ignoring #{inspect(raw)}.")

        nil
    end
  end

  @doc """
  Warn about dates further ahead than `SKIPPER_MAX_QUARANTINE_DAYS`, or return
  `{:error, message}` when `SKIPPER_MAX_QUARANTINE_FAIL` is `true`. `entries`
  maps test ID to the instant the test is enabled again.
  """
  def check_max_quarantine(entries) do
    case days_from_env("SKIPPER_MAX_QUARANTINE_DAYS") do
      nil -> :ok
      limit -> check(entries, limit, System.get_env("SKIPPER_MAX_QUARANTINE_FAIL") == "true")
    end
  end

  defp check(entries, limit, fail?) do
    today = Date.utc_today()

    # The stored instant is midnight after the last disabled day.
    too_long =
      for {id, until} <- entries,
          until != nil,
          Date.diff(DateTime.to_date(until), today) - 1 > limit,
          do: id

    message =
      "#{length(too_long)} test(s) disabled for more than #{limit} days " <>
        "(SKIPPER_MAX_QUARANTINE_DAYS): #{too_long |> Enum.sort() |> Enum.join(", ")}"

    cond do
      too_long == [] -> :ok
      fail? -> {:error, "[skipper] " <> message}
      true -> Log.alert(message)
    end
  end
end
