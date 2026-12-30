"""Point the 5gprod app at a model served in the cluster instead of OpenAI.

Two settings become environment variables so the in-cluster job finishes in
minutes: the isolation forest's tree count and how often a root-cause analysis
is requested. Also moves three imports that langchain 1.x no longer provides, because the
app's requirements.txt does not pin a version. Runs once while the image
builds, against the pinned Telco-AIX commit. Each
replacement must match exactly once, so a changed upstream file fails the build
instead of silently keeping an OpenAI call.
"""

import pathlib

EDITS = {
    "preprocess_data.py": [
        ("from langchain_openai import ChatOpenAI, OpenAIEmbeddings",
         "from langchain_openai import ChatOpenAI\nfrom local_embeddings import LocalEmbeddings"),
        ('os.environ["OPENAI_API_KEY"] = "your_openai_apikey"',
         'os.environ.setdefault("OPENAI_API_KEY", "not-needed")'),
        ("ChatOpenAI(temperature=0, model_name='gpt-4')",
         'ChatOpenAI(temperature=0, model_name=os.environ["LLM_MODEL"], base_url=os.environ["LLM_BASE_URL"], '
         'max_tokens=int(os.environ.get("LLM_MAX_TOKENS", "700")), timeout=300)'),
        ("OpenAIEmbeddings()", "LocalEmbeddings()"),
        ("str(analysis).split(", "analysis.content.split("),
        ("n_estimators=100,", 'n_estimators=int(os.environ.get("IF_TREES", "100")),'),
        ("ts.minute % 5 == 0", 'ts.minute % int(os.environ.get("RCA_EVERY_MINUTES", "5")) == 0'),
        ("from langchain.prompts import PromptTemplate", "from langchain_core.prompts import PromptTemplate"),
        ("from langchain.schema import Document", "from langchain_core.documents import Document"),
        ("from langchain.text_splitter import CharacterTextSplitter",
         "from langchain_text_splitters import CharacterTextSplitter"),
    ],
    "noc-web.py": [
        ("from langchain_openai import ChatOpenAI, OpenAIEmbeddings", "from local_embeddings import LocalEmbeddings"),
        ("OpenAIEmbeddings()", "LocalEmbeddings()"),
        ("from langchain.prompts import PromptTemplate", "from langchain_core.prompts import PromptTemplate"),
        ("from langchain.schema import Document", "from langchain_core.documents import Document"),
        ("from langchain.text_splitter import CharacterTextSplitter",
         "from langchain_text_splitters import CharacterTextSplitter"),
    ],
}

for name, edits in EDITS.items():
    path = pathlib.Path(name)
    text = path.read_text()
    for old, new in edits:
        if text.count(old) != 1:
            raise SystemExit(f"{name}: expected exactly one match of {old!r}, found {text.count(old)}")
        text = text.replace(old, new)
    path.write_text(text)
    print(f"patched {name}")
