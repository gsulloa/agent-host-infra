config {
  format = "compact"
}
plugin "terraform" {
  enabled = true
  preset  = "recommended"
}

# Pinned so local and future CI linting use the same ruleset.
# Bump together with .terraform-version; verify against upstream releases.
plugin "aws" {
  enabled = true
  version = "0.40.0"
  source  = "github.com/terraform-linters/tflint-ruleset-aws"
}
