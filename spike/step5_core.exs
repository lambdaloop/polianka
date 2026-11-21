# §12 step 5, core node: listens for edge links, writes transcripts.
dir = Path.expand("var/spike/step5-core")
File.rm_rf!(dir)
{:ok, _} = Polianka.Core.LinkListener.start_link(port: String.to_integer(System.get_env("PE_CORE_PORT", "18950")), dir: dir)
IO.puts("CORE UP")
Process.sleep(:infinity)
