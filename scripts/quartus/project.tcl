# Shared Quartus Prime Pro project setup for SoC and board synthesis scripts.

proc create_quartus_project {project family part top threads opt_mode include_dirs sources} {
    project_new -overwrite $project
    set_global_assignment -name FAMILY $family
    set_global_assignment -name DEVICE $part
    set_global_assignment -name TOP_LEVEL_ENTITY $top
    set_global_assignment -name NUM_PARALLEL_PROCESSORS $threads
    set_global_assignment -name VERILOG_INPUT_VERSION SYSTEMVERILOG_2012
    set_global_assignment -name VERILOG_CU_MODE MFCU
    set_global_assignment -name AUTO_DISCOVERY_AND_SORT OFF
    set_global_assignment -name VERILOG_MACRO "SYNTHESIS=1"
    set_global_assignment -name OPTIMIZATION_MODE $opt_mode
    set_global_assignment -name PROJECT_OUTPUT_DIRECTORY .
    foreach directory $include_dirs {
        set_global_assignment -name SEARCH_PATH $directory
    }
    foreach source $sources {
        if {[file extension $source] eq ".v"} {
            set_global_assignment -name VERILOG_FILE $source
        } else {
            set_global_assignment -name SYSTEMVERILOG_FILE $source
        }
    }
}
