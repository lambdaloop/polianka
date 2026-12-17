defmodule Polianka.Config.Schema.Scheduler do
  @moduledoc "Declared config keys: the cluster job scheduler (`Polianka.Scheduler`)."
  alias Polianka.Config.Schema.Key

  @entries [
    {:job_scheduler, :string, "none", :features, [:global, :user],
     "cluster job scheduler: lsf (bsub, bjobs, bkill; job grants, job watches, job caps) or none (no job commands); " <>
       "set it in the install file (<data dir>/config.toml) or the user file, never the project file"},
    {:job_host_example, :string, "", :features, [:global, :user],
     "login host the agent text gives as an example for job watches (empty: no example)"}
  ]

  @doc "The `%Key{}` declarations of this module."
  def keys, do: Enum.map(@entries, &Key.new/1)
end
