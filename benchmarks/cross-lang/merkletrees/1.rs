const MIN_DEPTH: u32 = 4;

struct Node {
    hash: Option<i64>,
    value: Option<i64>,
    left: Option<Box<Node>>,
    right: Option<Box<Node>>,
}

impl Node {
    fn new(depth: u32) -> Box<Node> {
        Box::new(if depth == 0 {
            Node {
                hash: None,
                value: Some(1),
                left: None,
                right: None,
            }
        } else {
            Node {
                hash: None,
                value: None,
                left: Some(Node::new(depth - 1)),
                right: Some(Node::new(depth - 1)),
            }
        })
    }

    /// The node's hash, computed on first use.
    fn cal_hash(&mut self) -> i64 {
        if let Some(hash) = self.hash {
            return hash;
        }
        let hash = self.value.unwrap_or_else(|| {
            let left = self.left.as_mut().map_or(0, |node| node.cal_hash());
            let right = self.right.as_mut().map_or(0, |node| node.cal_hash());
            left + right
        });
        self.hash = Some(hash);
        hash
    }

    fn check(&self) -> bool {
        self.hash.is_some()
            && (self.value.is_some()
                || self.left.as_ref().is_some_and(|node| node.check())
                    && self.right.as_ref().is_some_and(|node| node.check()))
    }
}

fn main() {
    let n = std::env::args().nth(1).map_or(10, |arg| arg.parse().unwrap());
    let max_depth = n.max(MIN_DEPTH + 2);
    let stretch_depth = max_depth + 1;
    {
        let mut stretch = Node::new(stretch_depth);
        let hash = stretch.cal_hash();
        println!(
            "stretch tree of depth {stretch_depth}\t root hash: {hash} check: {}",
            stretch.check()
        );
    }
    let mut long_lived = Node::new(max_depth);

    for depth in (MIN_DEPTH..=max_depth).step_by(2) {
        let iterations = 1 << (max_depth - depth + MIN_DEPTH);
        let sum: i64 = (0..iterations).map(|_| Node::new(depth).cal_hash()).sum();
        println!("{iterations}\t trees of depth {depth}\t root hash sum: {sum}");
    }
    let hash = long_lived.cal_hash();
    println!(
        "long lived tree of depth {max_depth}\t root hash: {hash} check: {}",
        long_lived.check()
    );
}
