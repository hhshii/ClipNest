#!/usr/bin/env python3
"""Regenerate the signed, trigger-free Shortcuts included in the iOS app.

Run on macOS only when changing the templates. Apple's signing service validates
each workflow. The inputs are the public action names and parameters below.
"""
import plistlib
import subprocess
import tempfile
import uuid
from pathlib import Path

OUTPUT = Path(__file__).resolve().parents[1] / "Apps/ClipNestIOS/Shortcuts"
TEMPLATES = {
    "smart": "剪存接力",
    "send": "发到 Mac",
    "pull": "从 Mac 取回",
    "sendChanges": "剪存自动发送",
    "pullUpdates": "剪存自动取回",
}


def action(identifier, **parameters):
    return {"WFWorkflowActionIdentifier": identifier, "WFWorkflowActionParameters": parameters}


def workflow(mode):
    def uid(key):
        return str(uuid.uuid5(uuid.NAMESPACE_URL, f"app.fawen.clipnest:{mode}:{key}")).upper()

    def output(key, name):
        return {
            "Value": {"Type": "ActionOutput", "OutputUUID": uid(key), "OutputName": name},
            "WFSerializationType": "WFTextTokenAttachment",
        }

    def text_token(variable):
        return {
            "Value": {"string": "\ufffc", "attachmentsByRange": {"{0, 1}": variable["Value"]}},
            "WFSerializationType": "WFTextTokenString",
        }

    def clipboard_input():
        # The Shortcuts runner rejects inline IntentFile values above 10 MiB
        # before the app can run. Extracting a temporary archive makes Shortcuts
        # pass an on-disk file. Keep small values in their native representation.
        clipboard = output("first", "列表中的项目")
        size = output("first", "列表中的项目")
        size["Value"]["Aggrandizements"] = [
            {"Type": "WFCoercionVariableAggrandizement", "CoercionItemClass": "WFGenericFileContentItem"},
            {"Type": "WFPropertyVariableAggrandizement", "PropertyName": "File Size"},
        ]
        group = uid("size")
        conditional = "is.workflow.actions.conditional"
        # Converting a URL to a file can ask Shortcuts to download the webpage.
        # Convert rich text through the Text action too. File coercion alone
        # appends an extra paragraph break to some HTML clipboard selections.
        return [
            action("is.workflow.actions.getclipboard", UUID=uid("input")),
            # File Size has no quantity when the pasteboard is empty. A smart
            # pull still needs to run with nil input in that case.
            action(conditional, WFControlFlowMode=0, GroupingIdentifier=uid("hasInput"), WFCondition=100,
                   WFInput={"Type": "Variable", "Variable": output("input", "剪贴板")}),
            action("is.workflow.actions.getitemfromlist", UUID=uid("first"),
                   WFItemSpecifier="First Item", WFInput=output("input", "剪贴板")),
            action("is.workflow.actions.getitemtype", UUID=uid("type"), WFInput=clipboard),
            action("is.workflow.actions.text.match", UUID=uid("textType"), text=text_token(output("type", "类型")),
                   WFMatchTextPattern="(?i)^(URL|Rich Text|RTF|富文本|多信息文本|格式化文本|RTF 格式文字)$"),
            action(conditional, WFControlFlowMode=0, GroupingIdentifier=uid("text"), WFCondition=100,
                   WFInput={"Type": "Variable", "Variable": output("textType", "匹配项")}),
            action("is.workflow.actions.gettext", UUID=uid("plain"), WFTextActionText=text_token(clipboard)),
            action(conditional, WFControlFlowMode=1, GroupingIdentifier=uid("text")),
            action(conditional, WFControlFlowMode=0, GroupingIdentifier=group, WFCondition=2,
                   WFInput={"Type": "Variable", "Variable": size},
                   WFMeasurement={"Value": {"Unit": "MB", "Magnitude": "9"},
                                  "WFSerializationType": "WFQuantityFieldValue"}),
            action("is.workflow.actions.makezip", UUID=uid("archive"), WFInput=clipboard, WFArchiveFormat="zip"),
            action("is.workflow.actions.unzip", UUID=uid("extracted"), WFArchive=output("archive", "归档")),
            action(conditional, WFControlFlowMode=1, GroupingIdentifier=group),
            action("is.workflow.actions.getvariable", UUID=uid("original"), WFVariable=clipboard),
            action(conditional, WFControlFlowMode=2, GroupingIdentifier=group, UUID=uid("sized")),
            action(conditional, WFControlFlowMode=2, GroupingIdentifier=uid("text"), UUID=uid("typed")),
            action(conditional, WFControlFlowMode=1, GroupingIdentifier=uid("hasInput")),
            action("is.workflow.actions.nothing"),
            action(conditional, WFControlFlowMode=2, GroupingIdentifier=uid("hasInput"), UUID=uid("prepared")),
        ]

    actions = []
    parameters = {"direction": mode, "UUID": uid("handoff"), "ShowWhenRun": False}
    if mode != "pull":
        actions.extend(clipboard_input())
        parameters["content"] = output("prepared", "如果结果")
    actions.append(action("app.fawen.clipnest.ClipboardHandoffIntent", **parameters))
    if mode not in ("send", "sendChanges"):
        # "Has any value" prevents a send, empty response or timeout from clearing the clipboard.
        value = output("handoff", "取回的内容")
        actions.append(action("is.workflow.actions.conditional", WFControlFlowMode=0,
                              GroupingIdentifier=uid("wrap"), WFCondition=100,
                              WFInput={"Type": "Variable", "Variable": value}))
        actions.append(action("is.workflow.actions.setclipboard", WFInput=value, WFLocalOnly=True, UUID=uid("copied")))
        actions.append(action("is.workflow.actions.conditional", WFControlFlowMode=2,
                              GroupingIdentifier=uid("wrap"), UUID=uid("end")))
        # The pasteboard is the destination. Do not return its contents to the caller.
        actions.append(action("is.workflow.actions.nothing"))
    return {
        "WFWorkflowMinimumClientVersionString": "900",
        "WFWorkflowMinimumClientVersion": 900,
        "WFWorkflowClientVersion": "4018.0.4",
        "WFWorkflowHasOutputFallback": False,
        "WFWorkflowOutputContentItemClasses": [],
        "WFWorkflowInputContentItemClasses": [],
        "WFWorkflowImportQuestions": [],
        "WFWorkflowActions": actions,
        "WFWorkflowTypes": [],
        "WFQuickActionSurfaces": [],
        "WFWorkflowHasShortcutInputVariables": False,
        "WFWorkflowIcon": {"WFWorkflowIconStartColor": 2071128575, "WFWorkflowIconGlyphNumber": 61440},
    }


def main():
    OUTPUT.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=OUTPUT.parent) as directory:
        for mode, name in TEMPLATES.items():
            source = Path(directory) / f"{mode}.wflow"
            signed = Path(directory) / f"{name}.shortcut"
            source.write_bytes(plistlib.dumps(workflow(mode), fmt=plistlib.FMT_BINARY))
            subprocess.run(["shortcuts", "sign", "--mode", "anyone", "--input", source, "--output", signed], check=True)
        for signed in Path(directory).glob("*.shortcut"):
            signed.replace(OUTPUT / signed.name)


if __name__ == "__main__":
    main()
