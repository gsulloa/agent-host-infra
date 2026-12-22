# Secrets start as a placeholder that the handler refuses; real values are set
# out of band with `aws ssm put-parameter --overwrite --key-id alias/agent-host`.
# SSM then reports the alias as KeyId while the config uses the CMK ARN, so both
# value and key_id are ignored: Terraform never rewrites a secret after creation.
resource "aws_ssm_parameter" "token" {
  name   = local.token_param_name
  type   = "SecureString"
  value  = "REPLACE_ME"
  key_id = var.kms_key_arn
  tags   = var.tags

  lifecycle {
    ignore_changes  = [value, key_id]
    prevent_destroy = true
  }
}

resource "aws_ssm_parameter" "session_key" {
  name   = local.session_key_param_name
  type   = "SecureString"
  value  = "REPLACE_ME"
  key_id = var.kms_key_arn
  tags   = var.tags

  lifecycle {
    ignore_changes  = [value, key_id]
    prevent_destroy = true
  }
}

# Fixed command documents: the Lambda may send only these, so it can never run
# arbitrary shell on the host. The hold seconds are the single input and are
# validated here, by the Lambda and again by the host script.
resource "aws_ssm_document" "remote_status" {
  name            = "${var.name}-RemoteStatus"
  document_type   = "Command"
  document_format = "JSON"
  target_type     = "/AWS::EC2::Instance"
  tags            = var.tags

  content = jsonencode({
    schemaVersion = "2.2"
    description   = "Read the allowlisted agent host status."
    mainSteps = [{
      action = "aws:runShellScript"
      name   = "status"
      inputs = {
        timeoutSeconds = "20"
        runCommand     = ["${local.remote_bin} status"]
      }
    }]
  })
}

resource "aws_ssm_document" "remote_hold" {
  name            = "${var.name}-RemoteHold"
  document_type   = "Command"
  document_format = "JSON"
  target_type     = "/AWS::EC2::Instance"
  tags            = var.tags

  content = jsonencode({
    schemaVersion = "2.2"
    description   = "Set or clear the idle-shutdown hold."
    parameters = {
      seconds = {
        type           = "String"
        description    = "Hold seconds; 0 clears"
        allowedPattern = "^(0|[1-9][0-9]{0,4})$"
      }
    }
    mainSteps = [{
      action = "aws:runShellScript"
      name   = "hold"
      inputs = {
        timeoutSeconds = "20"
        runCommand     = ["${local.remote_bin} hold '{{ seconds }}'"]
      }
    }]
  })
}

resource "aws_ssm_document" "remote_stop" {
  name            = "${var.name}-RemoteStop"
  document_type   = "Command"
  document_format = "JSON"
  target_type     = "/AWS::EC2::Instance"
  tags            = var.tags

  content = jsonencode({
    schemaVersion = "2.2"
    description   = "Run pre-stop, stop the runtime and schedule a poweroff."
    mainSteps = [{
      action = "aws:runShellScript"
      name   = "stop"
      inputs = {
        timeoutSeconds = "90"
        runCommand     = ["${local.remote_bin} stop"]
      }
    }]
  })
}
