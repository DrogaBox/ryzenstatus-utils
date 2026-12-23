// Port access goes to the model of the chip (fake_chip.hpp).
#pragma once
#include <stdint.h>
typedef unsigned short i386_ioport_t;
void outb(i386_ioport_t port, uint8_t value);
uint8_t inb(i386_ioport_t port);
