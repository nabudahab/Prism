"""Validate UART bridge declarations and render their system wiring.

Called by SystemLayout. Component TOML, logical IO and target SoCs produce bridge
membership, source lists and SV port/body fragments. Rejects conflicting routes,
members in different peripheral clock domains and incompatible protocol or
application-restart contracts."""
from dataclasses import dataclass
from pathlib import Path

from scripts.build.components import Components, IDENTIFIER
from scripts.uart_upload import BOOT_SERVICE_BAUD

ROOT = Path(__file__).resolve().parents[2]


@dataclass(frozen=True)
class UARTBridge:
    """One physical byte transport for selected private SoC UARTs.

    rx/tx name logical system IO; targets retain declaration-order packet IDs.
    The bridge runs in the peripheral clock domain that all targets share, at
    the fixed transport baud. Buffer shapes and arbitration belong to the RTL
    component.
    """
    name: str
    rx: str
    tx: str
    targets: tuple[str, ...]
    component: str


def validate(layout):
    """Claim each target UART once and validate service, protocol, IO and clock contracts.

    Adds a layout.connections entry from each member's UART port to its internal
    <bridge>_<pin>_<index> wire. Returns (bridges, membership, sources, manifests);
    each bridge record holds its spec, protocol, manifest and derived clock.
    """
    bridges, membership, sources, manifests = {}, {}, [], []
    for bridge in layout.spec.uart_bridges:
        if not IDENTIFIER.fullmatch(bridge.name) or bridge.name in bridges:
            raise ValueError('UART bridge names must be unique RTL identifiers')
        path = (ROOT / bridge.component).resolve()
        components = Components()
        component = components.load(path)
        if component.get('interfaces', {}).get('transport') != 'prism_uart_bridge_v1':
            raise ValueError(f'{bridge.name}: unsupported UART bridge transport')
        protocol = component.get('protocol', {})
        # The host uploader's v1 frames use a 32-bit mask and 64-byte payloads.
        # The component supplies the RTL defaults for this protocol.
        if protocol != {'version': 1, 'baud': BOOT_SERVICE_BAUD, 'max_targets': 32, 'max_payload': 64}:
            raise ValueError(f'{bridge.name}: unsupported UART bridge protocol shape')
        for field, value in protocol.items():
            if type(value) is not int:
                raise ValueError(f'{path}: protocol.{field} must be an integer')
        if not bridge.targets or len(bridge.targets) > protocol['max_targets'] or len(set(bridge.targets)) != len(bridge.targets):
            raise ValueError(f'{bridge.name}: UART bridge requires 1..32 unique targets')
        for name in bridge.targets:
            if name not in layout.instances:
                raise ValueError(f'{bridge.name}: unknown or multiply bridged SoC {name}')
        # The bridge runs in the peripheral domain that every member shares.
        domains = {layout.instances[name].peripheral_clock for name in bridge.targets}
        if len(domains) != 1:
            raise ValueError(f'{bridge.name}: UART bridge targets must share one peripheral clock; got '
                             + ', '.join(sorted(domains)))
        clock = domains.pop()
        for signal, direction in ((bridge.rx, 'input'), (bridge.tx, 'output')):
            io = layout.io.get(signal)
            if io is None or io.direction != direction or io.width != 1:
                raise ValueError(f'{bridge.name}: UART bridge {direction} requires one-bit logical IO')
            if (direction == 'input' and io.clock is not None) or (direction == 'output' and io.clock != clock):
                raise ValueError(f'{bridge.name}: UART bridge IO clock mismatch; RX must be asynchronous')
            if signal in {s for record in bridges.values() for s in (record['spec'].rx, record['spec'].tx)}:
                raise ValueError(f'{bridge.name}: UART bridge IO already owned')
        for index, name in enumerate(bridge.targets):
            if name in membership:
                raise ValueError(f'{bridge.name}: unknown or multiply bridged SoC {name}')
            target = layout.layouts[name]
            if target.boot_service is None:
                raise ValueError(f'{name}: UART bridge members need a boot service; '
                                 f'{target.config_path} sets boot_service = false')
            if target.assembly.get('interfaces', {}).get('application_restart') != 'prism_rv32_rom_restart_v2':
                raise ValueError(f'{name}: UART bridge requires the declared RV32 hardware application-restart interface')
            # Validate the service and RAM execution contract before compiling its ROM.
            from scripts.build.software import boot_service
            service = boot_service(target)
            if service['transport'] != 'prism_uart_loader_v3':
                raise ValueError(f'{name}: UART bridge requires a prism_uart_loader_v3 boot service')
            for pin, port in service['logical_ports'].items():
                if (name, port) in layout.connections:
                    raise ValueError(f'{name}.{port}: UART bridge conflicts with direct routing')
                layout.connections[(name, port)] = f'{bridge.name}_{pin}_{index}'
            membership[name] = {'name': bridge.name, 'index': index, 'targets': list(bridge.targets),
                                'max_payload': protocol['max_payload'], 'version': protocol['version']}
        entry = components.entry(path, 'bridge')
        sources.extend(layout.component_sources(components, path, 'bridge'))
        manifests.extend(components.closure(path))
        bridges[bridge.name] = {'spec': bridge, 'protocol': protocol, 'manifest': path, 'clock': clock,
                                'top': entry['top'], 'clock_requirement': component.get('peripheral_clock')}
    return bridges, membership, list(dict.fromkeys(sources)), list(dict.fromkeys(manifests))


def render(layout):
    """Return bridge ports and SV wiring with declaration-order target bit assignments."""
    declarations, body = [], []
    for name, record in layout.uart_bridges.items():
        bridge = record['spec']
        # Cold validity reset is separate from the ordinary peripheral-domain reset.
        declarations.append(f'input wire {name}_cold_n_rst')
        count = len(bridge.targets)
        body += [f'wire [{count - 1}:0] {name}_reset;', f'wire [{count - 1}:0] {name}_target_rx, {name}_target_tx, {name}_valid;']
        # Stable declaration order assigns each private UART its vector bit.
        for index, target in enumerate(bridge.targets):
            body += [f'wire {name}_rx_{index} = {name}_target_rx[{index}];',
                     f'wire {name}_tx_{index};', f'assign {name}_target_tx[{index}] = {name}_tx_{index};']
        # The bridge converts the host stream into per-target serial/reset/validity signals.
        body.append(f'''{record['top']} #(.TARGETS({count})) {name}_bridge (
    .clk({record['clock']}_clk), .n_rst({record['clock']}_n_rst), .cold_n_rst({name}_cold_n_rst),
    .host_rx({bridge.rx}), .host_tx({bridge.tx}),
    .target_rx({name}_target_rx), .target_tx({name}_target_tx), .target_reset({name}_reset),
    .application_valid({name}_valid));''')
    return declarations, body
