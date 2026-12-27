defmodule Authmk.EtsStorageTest do
  use ExUnit.Case, async: true

  alias Authmk.Storage.ETS

  # Expired entries nobody reads again would otherwise fill the memory.
  test "expired entries are swept; the rest stay" do
    opts = [table: __MODULE__.Table]
    start_supervised!({ETS, opts ++ [sweep_interval: 20]})

    :ok = ETS.put(opts, "expired", "a", -1)
    :ok = ETS.put(opts, "fresh", "b", 60)
    :ok = ETS.put(opts, "forever", "c", nil)

    # Two sweeps: the timer goes on after the first.
    assert eventually(fn -> :ets.info(__MODULE__.Table, :size) == 2 end)
    :ok = ETS.put(opts, "expired", "a", -1)
    assert eventually(fn -> :ets.info(__MODULE__.Table, :size) == 2 end)

    assert ETS.get(opts, "fresh") == "b"
    assert ETS.get(opts, "forever") == "c"
  end

  defp eventually(check, tries \\ 100) do
    cond do
      check.() -> true
      tries == 0 -> false
      true -> Process.sleep(10) && eventually(check, tries - 1)
    end
  end
end
