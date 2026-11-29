# Вставьте этот блок в server.py бота — например, сразу после функции admin_panel()
# (рядом с остальными админ-командами). Больше ничего менять не нужно.
#
# После перезапуска бота админ отправляет боту команду /export_calendar —
# бот присылает файл calendar.json с уже разобранным учебным графиком.
# Этот файл импортируется в приложение (вкладка «График» → «Импортировать»).

@router.message(Command("export_calendar"))
@admin_only
async def export_calendar_cmd(message: Message):
    groups = await get_academic_calendar_groups()
    rows = []
    for g in groups:
        for r in await get_academic_calendar_for_group(g):
            rows.append({
                "group": g,
                "kind": r["kind"],
                "label": r["label"],
                "start_date": r["start_date"],
                "end_date": r["end_date"],
            })
    if not rows:
        await message.answer("Учебный график в базе пока пуст — нечего выгружать.")
        return
    payload = json.dumps(rows, ensure_ascii=False, indent=1).encode("utf-8")
    await message.answer_document(
        BufferedInputFile(payload, filename="calendar.json"),
        caption=f"Учебный график: групп {len(groups)}, периодов {len(rows)}",
    )
