proc restricted() [fs] {
  let text = run.text /bin/true
  print $text
}
print "restricted helper body"
