use shared.core
use sub.helper

let pair = core.Pair(left: 1, right: 2)
assert pair.left + pair.right == 3, "imported record type works"
let tag: core.Tag = core.Off
let tag_text = match tag {
  core.On => "on"
  core.Off => "off"
}
assert tag_text == "off", "imported enum constructor works"
assert core.add1(4) == 5, "direct import from subdirectory"
assert helper.double_add1(10) == 12, "cross-directory import through module_path"

let here = process.script_path()?.parent()
type HelperContract = module {
  export pure double_add1(x: Int) -> Int
}
let loaded = module.load(here / "sub" / "helper.xsh")?.require(HelperContract)?
assert loaded.double_add1(20) == 22, "module.load with contract resolves imports"

print "mods_probe: dotted imports across directories via xsht-config module_path and module.load contract"
