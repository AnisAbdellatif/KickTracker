defmodule KickTracker.ErrorIgnorer do
  @moduledoc """
  Keeps pages that don't exist out of ErrorTracker (`config :error_tracker,
  ignorer: ...`): an unknown channel, stream or category is a 404 for the
  visitor, and crawlers and stale links produce them all day.
  """

  @behaviour ErrorTracker.Ignorer

  @impl true
  def ignore?(%ErrorTracker.Error{kind: kind}, _context),
    do: kind == inspect(KickTrackerWeb.NotFoundError)
end
