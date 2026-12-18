# Pillow Lambda layer

resource "aws_lambda_layer_version" "pillow" {
  layer_name               = "${local.name_prefix}-pillow"
  description              = "Pillow image library for image resize/watermark"
  filename                 = "${path.module}/../../build/pillow-layer.zip"
  source_code_hash         = filebase64sha256("${path.module}/../../build/pillow-layer.zip")
  compatible_runtimes      = ["python3.12"]
  compatible_architectures = ["x86_64"]
}