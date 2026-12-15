defmodule PoliankaWeb.SessionLive.Attachments do
  @moduledoc "Images and files Lili attached to her message, shown in her bubble."
  use Phoenix.Component
  import PoliankaWeb.Components.Data, only: [g: 2]

  attr :list, :any, default: nil

  @doc """
  What Lili attached to her message (body.attachments: [%{sha256, name, bytes, mime}]): images as fixed-size
  thumbnails that open the lightbox, other files as a chip with name and size that opens (PDF, text) or
  downloads under its own name. The boxes have fixed sizes, so a thumbnail loading never moves the chat.
  """
  def atts(assigns) do
    {ims, files} = Enum.split_with(att_list(assigns.list), &String.starts_with?(&1.mime, "image/"))
    assigns = assign(assigns, ims: ims, files: files)

    ~H"""
    <div :if={@ims != []} class="timgs tatt">
      <a :for={a <- @ims} href={"/blob/#{a.sha}"} target="_blank" rel="noopener" data-no-pop title={a.name}><img src={"/blob/#{a.sha}/d/thumb480"} width="120" height="120" loading="lazy" decoding="async" alt={a.name} /></a>
    </div>
    <div :if={@files != []} class="tfiles">
      <a :for={a <- @files} class="tfile" href={"/blob/#{a.sha}"} target="_blank" rel="noopener" data-no-pop download={if(not a.inline, do: a.name)} title={a.name}><span class="tf-ic" aria-hidden="true">{a.ic}</span><span class="tf-n">{a.name}</span><span class="tf-s">{a.size}</span></a>
    </div>
    """
  end

  @inline_mimes ~w(application/pdf text/plain)

  defp att_list(l) when is_list(l) do
    for a <- Enum.take(l, 20), is_map(a), sha = g(a, :sha256), is_binary(sha), Regex.match?(~r/^[0-9a-f]{64}$/, sha) do
      mime = to_string(g(a, :mime) || "")
      name = to_string(g(a, :name) || "")

      %{
        sha: sha,
        mime: mime,
        name: if(name == "", do: String.slice(sha, 0, 12), else: name),
        size: PoliankaWeb.Uploads.human(g(a, :bytes)),
        inline: mime in @inline_mimes,
        ic: if(mime == "application/pdf", do: "PDF", else: "FILE")
      }
    end
  end

  defp att_list(_), do: []
end
