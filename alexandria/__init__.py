# Alexandria Protocol
# Free, verified 1-minute financial data
# "Data Freedom for All"

from .core import FoundryCore
from .harvester import SniperDownloader, BytesStreamAdapter
from .harvester_tradfi import TradFiHarvester
from .harvester_dukascopy import DukascopyHarvester
from .janitor import GapRepair
from .features import FeatureFoundry

__version__ = "1.0.0"
__all__ = [
    "FoundryCore",
    "SniperDownloader",
    "BytesStreamAdapter",
    "TradFiHarvester",
    "DukascopyHarvester",
    "GapRepair",
    "FeatureFoundry",
]
