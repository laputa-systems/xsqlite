##! Shared core module.
## Adds one to an integer.
export pure add1(x: Int) -> Int { x + 1 }
## A pair of integers.
export type Pair = {left: Int, right: Int}
## A two-state tag.
export enum Tag { On, Off }
