##! Shared traversal types and limits for B-tree readers.

## Direction of a tree scan: Forward is ascending key order, Backward is descending key order.
export enum Direction { Forward, Backward }

## Maximum pages on one root-to-leaf path that validation accepts.
export pure max_depth() -> Int {
  20
}
