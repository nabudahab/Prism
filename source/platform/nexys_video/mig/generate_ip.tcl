# Vivado reads the generated IP and its scoped PHY timing and pin constraints
# into the same project as the board design.
set preset [file join [file dirname [info script]] controller.prj]
file mkdir [file join $output ip]
create_ip -version 4.2 -force -name mig_7series -vendor xilinx.com -library ip -module_name prism_mig_ip -dir [file join $output ip]
set ip [get_ips prism_mig_ip]
set_property CONFIG.XML_INPUT_FILE [file normalize $preset] $ip
set_property generate_synth_checkpoint false [get_files [get_property IP_FILE $ip]]
generate_target all $ip
