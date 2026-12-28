const MIN_DEPTH: u32 = 4;

struct Node {
    children: Option<(Box<Node>, Box<Node>)>,
}

impl Node {
    fn new(depth: u32) -> Box<Node> {
        let children = (depth > 0).then(|| (Node::new(depth - 1), Node::new(depth - 1)));
        Box::new(Node { children })
    }

    fn check(&self) -> u32 {
        match &self.children {
            Some((left, right)) => 1 + left.check() + right.check(),
            None => 1,
        }
    }
}

fn main() {
    let n = std::env::args().nth(1).map_or(10, |arg| arg.parse().unwrap());
    let max_depth = n.max(MIN_DEPTH + 2);
    let stretch_depth = max_depth + 1;
    println!(
        "stretch tree of depth {stretch_depth}\t check: {}",
        Node::new(stretch_depth).check()
    );
    let long_lived = Node::new(max_depth);

    for depth in (MIN_DEPTH..=max_depth).step_by(2) {
        let iterations = 1 << (max_depth - depth + MIN_DEPTH);
        let sum: u32 = (0..iterations).map(|_| Node::new(depth).check()).sum();
        println!("{iterations}\t trees of depth {depth}\t check: {sum}");
    }
    println!("long lived tree of depth {max_depth}\t check: {}", long_lived.check());
}
