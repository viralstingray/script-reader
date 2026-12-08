<!-- expected title: alpha;open2;typed=hello;right;hover;shadow;frame;beta -->
# Action cues demo

[Open the test page -> open http://127.0.0.1:8377/actions-page.html; wait for "Action cues test page" 15]
This script drives the action cues test page while it is read aloud.

[Alpha -> click "Alpha"]
First the pointer travels to the Alpha button and clicks it.

[The second Open -> click "Open" #2]
Two buttons say Open, so this cue asks for the second one.

[Type a name -> click css "#name"; type "hello"; key tab]
It clicks the text box, types a word at a human pace, and tabs out of the box.

[Arrow key -> key right]
A right arrow goes to the page, the way a slide deck is advanced.

[Rest on the target -> hover "Hover target"; wait 0.5]
The pointer moves onto a target and stays there without clicking.

[Inside a shadow root -> click "Shadow button"]
This button lives inside a shadow root.

[Inside a frame -> click "Frame button"]
And this one lives inside a frame.

[Down the page -> scroll to "Beta"]
Beta is far below, so the page scrolls until it is in the middle of the window.

[Beta -> click "Beta"]
Then the pointer clicks it, and the tab title holds the whole story.
