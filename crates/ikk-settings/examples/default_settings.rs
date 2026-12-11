//! Prints the settings of a first start (what the program writes when no
//! settings file exists yet) as JSON.

fn main() {
    println!(
        "{}",
        ikk_settings::Settings::default().to_json().expect("settings as JSON")
    );
}
