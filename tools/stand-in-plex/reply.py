"""What the media server's answers share."""
import hostile
from serving import Reply
from world import MACHINE

def error(code, text):
    return Reply.json({"errors": [{"code": code, "message": "Stand-in: " + text, "status": code}]}, code)


def machine(request):
    return "stand-in-stranger-9999" if "stranger" in request.faults else MACHINE


def container(request, app, value):
    """A MediaContainer, spoiled when the "hostile" fault is on."""
    how = request.faults.get("hostile", {}).get("kind")
    if how:
        hostile.spoil(value.get("Metadata", []), how, app.trap())
        for hub in value.get("Hub", []):
            hostile.spoil(hub["Metadata"], how, app.trap())
    return hostile.reply(value)
