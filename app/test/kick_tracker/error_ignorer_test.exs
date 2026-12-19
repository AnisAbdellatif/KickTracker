defmodule KickTracker.ErrorIgnorerTest do
  use ExUnit.Case, async: true

  alias KickTracker.ErrorIgnorer

  test "ignores a page that doesn't exist, keeps any other error" do
    assert ErrorIgnorer.ignore?(%ErrorTracker.Error{kind: "KickTrackerWeb.NotFoundError"}, %{})
    refute ErrorIgnorer.ignore?(%ErrorTracker.Error{kind: "RuntimeError"}, %{})
  end
end
