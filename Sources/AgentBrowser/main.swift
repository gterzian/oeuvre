import AgentBrowserCore
import Foundation

// MLX's default command-buffer budget on this GPU family is 40 operations or
// 40 MB. A 4B training step that forwards the whole turn can fill such a buffer
// with enough work for the Metal watchdog to terminate it with
// kIOGPUCommandBufferCallbackErrorImpactingInteractivity. Split earlier, so
// each buffer stays short enough to interleave with the window server; an
// operator can still override either value in the environment.
setenv("MLX_MAX_OPS_PER_BUFFER", "16", 0)
setenv("MLX_MAX_MB_PER_BUFFER", "8", 0)

AgentBrowserApplication.run()
