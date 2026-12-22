# The pairing token and the cookie key are created and rotated out of band with
# put_control_secret (docs/control-app.md). Terraform must not manage them: a
# refresh would store the decrypted values in the state. Forget the former
# resources without deleting the parameters.
removed {
  from = aws_ssm_parameter.token

  lifecycle {
    destroy = false
  }
}

removed {
  from = aws_ssm_parameter.session_key

  lifecycle {
    destroy = false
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
