##! Subdirectory helper module.
use shared.core
## Adds two using the shared core module.
export pure double_add1(x: Int) -> Int { core.add1(core.add1(x)) }
