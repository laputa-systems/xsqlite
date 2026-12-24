let marker = fp"{args[0]}"
defer { marker.write("cleaned") ?? { |_| () } }
marker.write("ready")?
time.sleep(30s)?
