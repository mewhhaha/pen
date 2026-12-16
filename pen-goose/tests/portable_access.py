"""Drive Pen's Windows window from an independent UI Automation client."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

from services import recorded_events


# Limit discovery to the device started by this player. The client runs
# separately so its UIA calls never block the player's window thread.
CLIENT = r"""
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
$element = [System.Windows.Automation.AutomationElement]
$scope = [System.Windows.Automation.TreeScope]::Descendants
$range = [System.Windows.Automation.RangeValuePattern]::Pattern
$name = [System.Windows.Automation.PropertyCondition]::new($element::NameProperty, 'Volume')
$deadline = [DateTime]::UtcNow.AddSeconds(15)
while ([DateTime]::UtcNow -lt $deadline) {
    Start-Sleep -Milliseconds 100
    $device = Get-Process -Name pen-window -ErrorAction SilentlyContinue |
        Where-Object { $_.Path -eq $env:PEN_TEST_WINDOW -and $_.MainWindowHandle -ne 0 } |
        Select-Object -First 1
    if (!$device) { continue }
    $window = $element::FromHandle($device.MainWindowHandle)
    $slider = $window.FindFirst($scope, $name)
    if (!$slider) { continue }
    $pattern = $slider.GetCurrentPattern($range)
    if ($pattern.Current.Value -ne 50 -or $pattern.Current.Maximum -ne 100) {
        throw 'Unexpected slider range'
    }
    $pattern.SetValue(72.5)
    exit 0
}
throw 'Volume was not exposed to UI Automation'
"""


def check_uia(exe, root):
    # Use the packaged interpreter so this test can load the UI fixture
    # without replacing the package's signed, game-specific guest library.
    with tempfile.TemporaryDirectory(dir=root) as scratch:
        path = Path(scratch).resolve()
        for name in (exe.name, "pen-window.exe", "SDL2.dll", "libopusfile-0.dll",
                     "accesskit.dll", "pen-access-callbacks.dll"):
            shutil.copyfile(exe.parent / name, path / name)
        env = dict(os.environ, SDL_VIDEODRIVER="windows", SDL_RENDER_DRIVER="software",
                   SDL_AUDIODRIVER="dummy", PEN_STEAM="0", PEN_KERNELS="0",
                   PEN_TEST_WINDOW=str(path / "pen-window.exe"))
        recording = path / "actions.penrec"
        with subprocess.Popen([path / exe.name, "--window", "--software", "--mute",
                               "--size", "320x240", "--fps", "30", "--frames", "600",
                               "--game", "../controls", "--record-input", recording],
                              cwd=path, env=env) as player:
            try:
                subprocess.run(["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", CLIENT],
                               env=env, check=True, timeout=25)
                assert player.wait(timeout=30) == 0
            finally:
                if player.poll() is None:
                    player.terminate()
        actions = [e for frame in recorded_events(recording) for e in frame if e[0] == 12]
        assert (12, 5, 10, 72.5, 0) in actions, actions
    print("[PASS] Windows UI Automation read the game slider and changed its recorded value")
