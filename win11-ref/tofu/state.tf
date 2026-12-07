terraform {
  # State stays local to whoever runs tofu, and is git-ignored (see .gitignore).
  backend "local" {
    path = "tofu.tfstate"
  }
}
