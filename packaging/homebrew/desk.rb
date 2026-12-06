class Desk < Formula
  desc "DCF-native container & workload orchestrator (single-binary Kubernetes alternative)"
  homepage "https://github.com/17robots/desk"
  version "0.15.1"
  license "MIT"

  on_macos do
    on_arm do
      url "https://github.com/17robots/desk/releases/download/v#{version}/desk-#{version}-macos-aarch64.tar.gz"
    end
  end

  on_linux do
    on_intel do
      url "https://github.com/17robots/desk/releases/download/v#{version}/desk-#{version}-linux-x86_64.tar.gz"
    end
  end

  def install
    bin.install "bin/desk"
  end

  test do
    assert_match "desk #{version}", shell_output("#{bin}/desk version")
  end
end
