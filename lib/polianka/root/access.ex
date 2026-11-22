defmodule Polianka.Root.Access do
  @moduledoc "Access templates and prompt lines (port of access/index.ts templateFor/accessParts/accessLine and access/cwd.ts effectivePromptLine)."

  def template_for(mode, role) do
    base = %{"read" => ["**"], "write" => [], "commit" => false, "network" => "on", "jobs" => false, "job_hosts" => [],
      "data_write" => [], "confirm_deletes" => false, "notes" => nil}
    case if(role == "reviewer", do: :reviewer, else: mode) do
      :reviewer -> %{base | "network" => "hub-only"}
      "ops" -> %{base | "jobs" => true, "confirm_deletes" => true}
      "build" -> %{base | "commit" => true}
      "studio" -> %{base | "commit" => true, "network" => "hub-only"}
      _ -> base
    end
  end

  defp short_list(xs, n \\ 3) do
    if length(xs) <= n, do: Enum.join(xs, ", "), else: Enum.join(Enum.take(xs, n), ", ") <> " +#{length(xs) - n}"
  end

  def access_parts(a) do
    cwd = a["cwd"]
    w = a["write"] || []
    jh = a["job_hosts"] || []
    dw = a["data_write"] || []
    parts = [if(w != [], do: "writes: #{short_list(w)}", else: "read-only")]
    parts = if cwd not in [nil, "", "."], do: ["in: #{cwd}/" | parts], else: parts
    parts ++
      if(a["commit"], do: ["commits"], else: []) ++
      ["network: #{a["network"]}"] ++
      [if(a["jobs"], do: "jobs: on" <> if(jh != [], do: " (#{short_list(jh)})", else: ""), else: "jobs: off")] ++
      if(dw != [], do: ["data: #{short_list(dw)}"], else: []) ++
      if a["confirm_deletes"], do: ["deletes: ask"], else: []
  end

  def access_line(a), do: Enum.join(access_parts(a), " · ")

  def effective_prompt_line(e, fallback) do
    if not is_map(e) or e["error"] not in [nil, false, ""] or !e["lines"] do
      fallback
    else
      w = (e["writes"] || []) |> Enum.reject(&(&1["kind"] == "commit")) |> Enum.map(&(&1["entry"] || &1["path"]))
      tmp_inside = get_in(e, ["tmp", "inside"])
      own =
        (e["always"] || [])
        |> Enum.filter(&(&1["by"] == "agent"))
        |> Enum.map(fn x -> if x["kind"] == "tmp", do: tmp_inside || x["path"], else: x["path"] end)

      Enum.join(
        [if(w != [], do: "writes #{Enum.join(w, ", ")}", else: "read-only"), "always #{Enum.join(own, ", ")}"] ++
          if(e["commit"], do: ["commits"], else: []) ++
          ["network #{e["network"]}", if(e["jobs"], do: "jobs on", else: "jobs off"),
           if(e["confirm_deletes"], do: "deletes ask Lili", else: "deletes no ask")],
        " · "
      )
    end
  end
end
