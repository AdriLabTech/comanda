# Comanda

Plataforma modular para restauración. Cada local tiene su propia instalación, con cuatro piezas:

- **Servidor y API** (C# · ASP.NET Core): identidad y roles, carta, pedidos, reservas, fidelización y tiempo real.
- **Web del cliente** (Angular): carta, carrito, pedido y seguimiento en vivo.
- **Escritorio del empleado** (Avalonia): tablero de pedidos, carta, clientes, ajustes y módulos.
- **Agente de actualización** (Rust): actualizaciones firmadas con copia de seguridad y vuelta atrás.

Las funciones opcionales (reservas, puntos, cupones y avisos) se activan y desactivan sin reinstalar.

> Proyecto intermodular de 2º de DAM (curso 2026/2027). El local, sus clientes y sus pedidos son ficticios.

## Estado

Fase 1, análisis y diseño. Las versiones exactas de cada tecnología se fijarán en un ADR en `docs/adr/`.

## Cómo trabajamos

- `main` siempre funciona: nadie trabaja directamente en ella.
- Cada tarea es una issue, sale en su rama y vuelve por Pull Request.
- Cada PR lo revisa y lo ejecuta la otra persona, y se fusiona con *Squash and merge*.
- Las decisiones de arquitectura quedan en `docs/adr/NNNN-titulo.md`.

## Autores

- Adrián Velasco Mañas ([@AdriLabTech](https://github.com/AdriLabTech))
- Rafa Luque ([@rluqgar](https://github.com/rluqgar))
