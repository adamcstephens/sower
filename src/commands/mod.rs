pub mod activator;
pub mod build;
pub mod client;
pub mod deploy;
pub mod garden;
pub mod seed;

fn is_store_basename(component: &str) -> bool {
    component.split_once('-').is_some_and(|(hash, name)| {
        hash.len() == 32
            && hash
                .bytes()
                .all(|byte| b"0123456789abcdfghijklmnpqrsvwxyz".contains(&byte))
            && !name.is_empty()
            && !name.contains('/')
    })
}
