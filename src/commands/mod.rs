pub mod activator;
pub mod build;
pub mod client;
pub mod deploy;
pub mod garden;
pub mod retention;
pub mod seed;

fn store_object_name(base: &str) -> bool {
    base.split_once('-').is_some_and(|(hash, name)| {
        hash.len() == 32
            && hash
                .bytes()
                .all(|b| b"0123456789abcdfghijklmnpqrsvwxyz".contains(&b))
            && !name.is_empty()
            && !name.contains('/')
    })
}
