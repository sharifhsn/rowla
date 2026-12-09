# Turns SIP off inside the QA VM only. Adapted from Cirrus Labs'
# macos-image-templates/templates/disable-sip.pkr.hcl (MIT).
packer {
  required_plugins {
    tart = {
      version = ">= 1.12.0"
      source  = "github.com/cirruslabs/tart"
    }
  }
}

variable "vm_name" {
  type = string
}

source "tart-cli" "tart" {
  vm_name      = "${var.vm_name}"
  recovery     = true
  headless     = true
  communicator = "none"
  boot_command = [
    # Choose "Options" to boot into macOS Recovery.
    "<wait60s><right><right><enter>",
    # Open Terminal.
    "<wait10s><leftAltOn>T<leftAltOff>",
    "<wait10s>csrutil disable<enter>",
    "<wait10s>y<enter>",
    "<wait10s>admin<enter>",
    "<wait10s>halt<enter>"
  ]
}

build {
  sources = ["source.tart-cli.tart"]
}
