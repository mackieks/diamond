#!/usr/bin/env python3
"""Stand-ins for the modules sim/equiv.sh treats as boxes when it checks lcd_top.

A stand-in has the module's own header (parameters and ports) and nothing inside but one
box_bits cell (sim/equiv_prims.v): every input goes into it, and so does the value of
every parameter; every output comes out of it. The checker pairs the two versions'
cells by name; it then has to prove that each input bit and each parameter is the same
in both versions, and takes the outputs as the same unknown values in both (the box
may do anything with what it's fed).

  equiv_boxes.py <out file> <verilog file> ...
"""
import re
import sys


def matching_paren(code, start):
    """the index of the ')' that closes the '(' at start"""
    depth = 0
    for i in range(start, len(code)):
        if code[i] == '(':
            depth += 1
        elif code[i] == ')':
            depth -= 1
            if depth == 0:
                return i
    raise ValueError('unbalanced parentheses')


def split_ports(port_text):
    """[(direction, name)] of an ANSI port list; a port without a direction of its own
    has the one before it"""
    ports = []
    direction = None
    depth = 0
    item = ''
    for ch in port_text + ',':
        if ch in '([{':
            depth += 1
        elif ch in ')]}':
            depth -= 1
        if ch == ',' and depth == 0:
            words = re.findall(r'[A-Za-z_]\w*', re.sub(r'\[[^\]]*\]', ' ', item))
            if words:
                if words[0] in ('input', 'output', 'inout'):
                    direction = words[0]
                ports.append((direction, words[-1]))
            item = ''
        else:
            item += ch
    return ports


def parameter_names(list_text):
    """the names in a module's parameter list (the text between its parentheses)"""
    names = []
    depth = 0
    item = ''
    for ch in list_text + ',':
        if ch in '([{':
            depth += 1
        elif ch in ')]}':
            depth -= 1
        if ch == ',' and depth == 0:
            declared = re.match(r'\s*parameter\b([^=]*)', item)
            if declared:
                names.append(re.findall(r'[A-Za-z_]\w*', declared.group(1))[-1])
            item = ''
        else:
            item += ch
    return names


def plain_ports(port_text):
    """An old-style port list may say "output reg x = 1'b0". The stand-in's outputs are
    wires that the box cell drives, so the "reg" and the start value go."""
    lines = []
    for line in port_text.split('\n'):
        code, slashes, comment = line.partition('//')
        code = re.sub(r'\boutput\s+reg\b', 'output wire', code)
        code = re.sub(r'\s*=[^,]*', '', code)
        lines.append(code + (' ' if slashes and not code.endswith(' ') else '') + slashes + comment)
    return '\n'.join(lines)


def stand_in(text, path):
    """the stand-in module for the module in text"""
    code = re.sub(r'//[^\n]*', lambda m: ' ' * len(m.group(0)), text)
    m = re.search(r'^module\s+(\w+)\s*', code, re.M)
    if not m:
        raise SystemExit('%s: no module' % path)
    name = m.group(1)
    open_paren = m.end()
    parameters = []
    if code[open_paren] == '#':                       # the parameter list comes first
        list_open = code.index('(', open_paren)
        list_close = matching_paren(code, list_open)
        parameters = parameter_names(code[list_open + 1:list_close])
        open_paren = code.index('(', list_close + 1)
    close_paren = matching_paren(code, open_paren)
    header_end = code.index(';', close_paren) + 1
    includes = re.findall(r'^`include[^\n]*\n', code[:m.start()], re.M)

    port_text = plain_ports(text[open_paren + 1:close_paren])
    ports = split_ports(re.sub(r'//[^\n]*', '', port_text))
    inputs = [p for d, p in ports if d == 'input']
    outputs = [p for d, p in ports if d == 'output']
    if len(inputs) + len(outputs) != len(ports) or not inputs or not outputs:
        raise SystemExit('%s: needs inputs and outputs, and no inouts' % path)

    def width(names):
        return ' + '.join('$bits(%s)' % n for n in names)

    def concat(names):
        return '{' + ', '.join(names) + '}'

    header = text[m.start():open_paren + 1] + port_text + text[close_paren:header_end]

    # each parameter's value as PARAMETER_BITS bits, fed to the box like an input
    values = ''.join('    wire [%d:0] box_parameter_%s = %s;\n' % (PARAMETER_BITS - 1, p, p)
                     for p in parameters)
    fed = inputs + ['box_parameter_' + p for p in parameters]

    return ''.join(includes) + header + '\n' + values + '''    (* keep *)
    box_bits #(
        .NI (%s),
        .NO (%s),
        .ID ("%s")
    ) box (
        .i (%s),
        .o (%s)
    );
endmodule
''' % (width(fed), width(outputs), name, concat(fed), concat(outputs))


# wide enough for every parameter of the boxed modules (a string of up to 8 letters)
PARAMETER_BITS = 64


def main():
    out, files = sys.argv[1], sys.argv[2:]
    parts = ['// generated by sim/equiv_boxes.py for sim/equiv.sh - do not edit\n']
    for path in files:
        parts.append(stand_in(open(path, encoding='utf-8').read(), path))
    with open(out, 'w', newline='\n') as f:
        f.write('\n'.join(parts))


main()
