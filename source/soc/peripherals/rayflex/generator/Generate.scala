// Writes RayFlex's UnifiedDatapath as one SystemVerilog file into the directory
// args(0) names. None leaves out the vector distance operations.
import raytracer_datapath.{RaytracerParams, UnifiedDatapath}

object Generate extends App {
  circt.stage.ChiselStage.emitSystemVerilogFile(
    new UnifiedDatapath(RaytracerParams(
      io_recorded_float = false,
      internal_recorded_float = true,
      support_euclidean = None
    )),
    Array("--target-dir", args(0)),
    // Plain declarations that every supported synthesis tool and simulator reads.
    Array(
      "-disable-all-randomization",
      "-strip-debug-info",
      "--lowering-options=disallowLocalVariables,disallowPackedArrays"
    )
  )
}
